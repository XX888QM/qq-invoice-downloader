using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace QQInvoice;

public sealed record RemoteFile(byte[] Data, Uri Url, string? SuggestedName);

public enum DownloadFailure { MissingAttachment, MissingUrl, NotInvoiceLink, NotFileLink, NeedsBrowser, HttpStatus }

public sealed class DownloadException(DownloadFailure failure, int status = 0) : Exception(Describe(failure, status))
{
    public DownloadFailure Failure { get; } = failure;

    private static string Describe(DownloadFailure failure, int status) => failure switch
    {
        DownloadFailure.MissingAttachment => "附件内容还没加载，请等扫描完成后再下载",
        DownloadFailure.MissingUrl => "发票链接为空",
        DownloadFailure.NotInvoiceLink => "链接没有直接返回 PDF/OFD，可先在浏览器打开",
        DownloadFailure.NotFileLink => "链接没有直接返回 PDF/ZIP 文件，可先在浏览器打开",
        DownloadFailure.NeedsBrowser => "这是网页入口，请点打开查看",
        _ => $"下载失败，服务器返回 HTTP {status}"
    };
}

public static partial class Downloader
{
    private const string UserAgent = "Mozilla/5.0 AppleWebKit/605.1.15 Safari/605.1.15";
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(60), MaxResponseContentBufferSize = 100_000_000 };

    private static readonly string[] GenericNames =
    [
        "发票pdf文件下载", "下载发票", "点击查看发票", "点击查看ofd发票",
        "点击立即获取", "发票链接", "查看发票", "ofd发票下载", "发票pdf下载"
    ];

    private static readonly string[] ReservedNames =
    [
        "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
    ];

    public static Task<string> SaveAsync(Resource resource, string folder, CancellationToken token) =>
        SaveAsync(resource, folder, FetchAsync, token);

    public static async Task<string> SaveAsync(
        Resource resource,
        string folder,
        Func<Uri, CancellationToken, Task<RemoteFile>> fetch,
        CancellationToken token)
    {
        Directory.CreateDirectory(folder);

        if (resource.IsAttachment)
        {
            if (resource.Data is not { Length: > 0 } data) throw new DownloadException(DownloadFailure.MissingAttachment);
            var extension = resource.Kind == ResourceKind.PdfAttachment
                ? "pdf"
                : Path.GetExtension(resource.Name).TrimStart('.').ToLowerInvariant();
            return await WriteAsync(folder, PreferredName(resource, null, null, extension), data, token);
        }

        if (resource.Kind == ResourceKind.InvoiceLink && resource.Data is { } cached)
        {
            var extension = resource.Url is { } source && Extension(source) == "ofd" ? "ofd" : "pdf";
            var name = PreferredName(resource, null, null, extension);
            Validate(cached, ResourceKind.InvoiceLink, name);
            return await WriteAsync(folder, name, cached, token);
        }

        if (resource.Url is not { } url) throw new DownloadException(DownloadFailure.MissingUrl);

        RemoteFile file;
        if (resource.Kind == ResourceKind.WebEntry)
        {
            file = await ResolveWebEntryAsync(url, fetch, token);
        }
        else
        {
            var target = await ResolveNuoNuoAsync(Secure(url), token) ?? url;
            file = await fetch(Secure(target), token);
            Validate(file.Data, resource.Kind, Uri.UnescapeDataString(file.Url.AbsolutePath));
        }
        return await WriteAsync(folder, PreferredName(resource, file.SuggestedName, file.Url, ExtensionFor(file)), file.Data, token);
    }

    private static async Task<string> WriteAsync(string folder, string name, byte[] data, CancellationToken token)
    {
        var path = UniquePath(folder, name);
        var temporary = path + ".part";
        try
        {
            await File.WriteAllBytesAsync(temporary, data, token);
            File.Move(temporary, path);
        }
        finally
        {
            if (File.Exists(temporary)) File.Delete(temporary);
        }
        return path;
    }

    private static string Extension(Uri url) =>
        Path.GetExtension(Uri.UnescapeDataString(url.AbsolutePath)).TrimStart('.').ToLowerInvariant();

    private static string ExtensionFor(RemoteFile file)
    {
        if (IsPdf(file.Data)) return "pdf";
        return Extension(file.Url) == "ofd" ? "ofd" : "zip";
    }

    public static string PreferredName(Resource resource, string? suggested, Uri? url, string extension)
    {
        var source = url ?? resource.Url;
        var display = resource.Name.Trim().Trim('/');
        var fallback = display.Length == 0 ? $"invoice-{resource.Uid}" : display;

        if (resource.IsAttachment) return EnsureExtension(Sanitize(fallback), extension);

        var fromUrl = NameFromUrl(source);
        var chosen = new[] { suggested?.Trim().Trim('/'), fromUrl }.FirstOrDefault(n => n != null && IsOriginalName(n))
            ?? fromUrl
            ?? fallback;
        return EnsureExtension(Sanitize(chosen), extension);
    }

    private static string? NameFromUrl(Uri? url)
    {
        if (url is null) return null;
        var path = Uri.UnescapeDataString(url.AbsolutePath).Trim('/');
        var name = path[(path.LastIndexOf('/') + 1)..];
        return IsOriginalName(name) ? name : null;
    }

    private static bool IsOriginalName(string name)
    {
        var cleaned = name.Trim('/', '\\');
        if (cleaned.Length == 0) return false;
        var extension = Path.GetExtension(cleaned).ToLowerInvariant();
        var stem = Path.GetFileNameWithoutExtension(cleaned);
        if (stem.Length == 0 || GenericNames.Contains(stem.ToLowerInvariant())) return false;
        return extension is ".pdf" or ".ofd" or ".zip" || stem.Count(char.IsDigit) >= 8;
    }

    private static string EnsureExtension(string name, string extension) =>
        extension.Length == 0 || name.EndsWith("." + extension, StringComparison.OrdinalIgnoreCase)
            ? name
            : name + "." + extension;

    public static string Sanitize(string name)
    {
        var clean = new StringBuilder();
        foreach (var character in name)
            clean.Append(character < 32 || "/\\?%*|\"<>:".Contains(character) ? '-' : character);
        var result = clean.ToString().Trim().TrimEnd('.', ' ');
        if (result.Length > 120) result = result[..120].TrimEnd('.', ' ');
        if (result.Length == 0) return "invoice";
        var stem = result.Split('.')[0].TrimEnd();
        return ReservedNames.Contains(stem, StringComparer.OrdinalIgnoreCase) ? "_" + result : result;
    }

    private static string UniquePath(string folder, string name)
    {
        var path = Path.Combine(folder, name);
        var stem = Path.GetFileNameWithoutExtension(name);
        var extension = Path.GetExtension(name);
        for (var index = 2; File.Exists(path); index++) path = Path.Combine(folder, $"{stem}-{index}{extension}");
        return path;
    }

    public static Uri? WeChatScheme(Uri? url)
    {
        if (!Resource.IsWeChatUrl(url)) return null;
        var ticket = url!.AbsolutePath.Trim('/');
        return Ticket().IsMatch(ticket) ? new Uri("weixin://dl/business/?t=" + ticket) : null;
    }

    public static async Task<RemoteFile> ResolveWebEntryAsync(
        Uri url,
        Func<Uri, CancellationToken, Task<RemoteFile>> fetch,
        CancellationToken token)
    {
        var first = await fetch(url, token);
        if (IsDirectFile(first.Data)) return first;
        var next = DirectFileUrl(TextDecoding.Decode(first.Data), first.Url);
        if (next is null || next.AbsoluteUri == first.Url.AbsoluteUri) throw new DownloadException(DownloadFailure.NeedsBrowser);
        var second = await fetch(next, token);
        return IsDirectFile(second.Data) ? second : throw new DownloadException(DownloadFailure.NeedsBrowser);
    }

    public static Uri? DirectFileUrl(string html, Uri baseUrl)
    {
        Uri? best = null;
        var bestRank = int.MaxValue;
        foreach (Match match in Href().Matches(LinkExtractor.DecodeEntities(html)))
        {
            if (!Uri.TryCreate(baseUrl, LinkExtractor.FirstCapture(match), out var absolute)) continue;
            if (absolute.Scheme is not ("http" or "https")) continue;
            var path = Uri.UnescapeDataString(absolute.AbsolutePath).ToLowerInvariant();
            var query = absolute.Query.ToLowerInvariant();
            var rank = path.EndsWith(".pdf") || query.Contains(".pdf") ? 0
                : path.EndsWith(".ofd") || query.Contains(".ofd") ? 1
                : path.EndsWith(".zip") || query.Contains(".zip") ? 2
                : int.MaxValue;
            if (rank >= bestRank) continue;
            best = absolute;
            bestRank = rank;
        }
        return best;
    }

    public static async Task<(string? Amount, byte[] Data)?> PreviewAsync(Resource resource, CancellationToken token)
    {
        if (resource.Kind != ResourceKind.InvoiceLink || resource.Url is not { } url) return null;
        try
        {
            var target = await ResolveNuoNuoAsync(Secure(url), token) ?? url;
            var file = await FetchAsync(Secure(target), token);
            var name = Uri.UnescapeDataString(file.Url.AbsolutePath);
            Validate(file.Data, ResourceKind.InvoiceLink, name);
            var amount = IsPdf(file.Data)
                ? Classifier.AmountFrom(new MailAttachment(Path.GetFileName(name), "application/pdf", file.Data))
                : null;
            return (amount, file.Data);
        }
        catch (Exception error) when (error is HttpRequestException or DownloadException or TaskCanceledException or JsonException)
        {
            return null;
        }
    }

    public static void Validate(byte[] data, ResourceKind kind, string name)
    {
        var pdf = IsPdf(data);
        switch (kind)
        {
            case ResourceKind.InvoiceLink:
                if (!pdf && !(name.EndsWith(".ofd", StringComparison.OrdinalIgnoreCase) && IsZip(data)))
                    throw new DownloadException(DownloadFailure.NotInvoiceLink);
                break;
            case ResourceKind.PdfAttachment:
                if (!pdf) throw new DownloadException(DownloadFailure.NotInvoiceLink);
                break;
            case ResourceKind.ArchiveLink:
            case ResourceKind.FileAttachment:
                if (!pdf && !IsZip(data)) throw new DownloadException(DownloadFailure.NotFileLink);
                break;
            default:
                throw new DownloadException(DownloadFailure.NeedsBrowser);
        }
    }

    public static Uri Secure(Uri url)
    {
        if (url.Scheme != "http") return url;
        var builder = new UriBuilder(url) { Scheme = "https", Port = url.IsDefaultPort ? -1 : url.Port };
        return builder.Uri;
    }

    public static string? RepairMojibake(string? name)
    {
        if (name is null || name.Any(c => c > 255)) return name;
        return TextDecoding.Strict(Encoding.UTF8.CodePage, Encoding.Latin1.GetBytes(name)) ?? name;
    }

    private static string? SuggestedName(HttpResponseMessage response)
    {
        var disposition = response.Content.Headers.ContentDisposition;
        var name = disposition?.FileNameStar ?? RepairMojibake(disposition?.FileName?.Trim('"'));
        if (name is null && response.Content.Headers.NonValidated.TryGetValues("Content-Disposition", out var values))
        {
            var match = RawFileName().Match(values.ToString());
            if (match.Success) name = RepairMojibake(match.Groups[1].Value);
        }
        return name;
    }

    private static async Task<RemoteFile> FetchAsync(Uri url, CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, Secure(url));
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        request.Headers.TryAddWithoutValidation("Accept", "text/html,application/pdf,application/ofd,application/zip,application/octet-stream,*/*");
        using var response = await Http.SendAsync(request, token);
        if (!response.IsSuccessStatusCode) throw new DownloadException(DownloadFailure.HttpStatus, (int)response.StatusCode);
        var data = await response.Content.ReadAsByteArrayAsync(token);
        return new RemoteFile(data, response.RequestMessage?.RequestUri ?? url, SuggestedName(response));
    }

    private static async Task<Uri?> ResolveNuoNuoAsync(Uri url, CancellationToken token)
    {
        if (url.Host != "nnfp.jss.com.cn") return null;
        using var open = new HttpRequestMessage(HttpMethod.Get, url);
        open.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        using var opened = await Http.SendAsync(open, token);
        var printUrl = opened.RequestMessage?.RequestUri ?? url;

        using var detail = NuoNuoRequest(printUrl);
        if (detail is null) return null;
        using var response = await Http.SendAsync(detail, token);
        return NuoNuoPdfUrl(await response.Content.ReadAsByteArrayAsync(token));
    }

    public static HttpRequestMessage? NuoNuoRequest(Uri printUrl)
    {
        var query = printUrl.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries)
            .Select(pair => pair.Split('=', 2))
            .GroupBy(pair => Uri.UnescapeDataString(pair[0]))
            .ToDictionary(group => group.Key, group => group.First().Length > 1 ? Uri.UnescapeDataString(group.First()[1]) : "");
        if (!query.TryGetValue("paramList", out var list)) return null;

        var request = new HttpRequestMessage(HttpMethod.Post, "https://nnfp.jss.com.cn/scan2/getIvcDetailShow.do")
        {
            Content = new FormUrlEncodedContent(new Dictionary<string, string>
            {
                ["paramList"] = list,
                ["code"] = query.GetValueOrDefault("code", ""),
                ["aliView"] = query.GetValueOrDefault("aliView", ""),
                ["invoiceDetailMiddleUri"] = "/scan-invoice/printQrcode",
                ["shortLinkSource"] = query.GetValueOrDefault("shortLinkSource", "")
            })
        };
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/x-www-form-urlencoded");
        request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
        request.Headers.TryAddWithoutValidation("Origin", "https://nnfp.jss.com.cn");
        request.Headers.Referrer = printUrl;
        return request;
    }

    public static Uri? NuoNuoPdfUrl(byte[] data)
    {
        try
        {
            using var document = JsonDocument.Parse(data);
            var root = document.RootElement;
            if (root.GetProperty("status").GetString() != "0000") return null;
            var value = root.GetProperty("data").GetProperty("invoiceSimpleVo").GetProperty("url").GetString();
            return Uri.TryCreate(value, UriKind.Absolute, out var url) && url.Scheme is "http" or "https" ? url : null;
        }
        catch (Exception error) when (error is JsonException or KeyNotFoundException or InvalidOperationException)
        {
            return null;
        }
    }

    private static bool IsPdf(byte[] data) => data.AsSpan().StartsWith("%PDF-"u8);

    private static bool IsZip(byte[] data) =>
        data.Length >= 4 && data[0] == 0x50 && data[1] == 0x4B
        && ((data[2] == 3 && data[3] == 4) || (data[2] == 5 && data[3] == 6) || (data[2] == 7 && data[3] == 8));

    private static bool IsDirectFile(byte[] data) => IsPdf(data) || IsZip(data);

    [GeneratedRegex("""href\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))""", RegexOptions.IgnoreCase)]
    private static partial Regex Href();

    [GeneratedRegex("^[A-Za-z0-9_-]+$")]
    private static partial Regex Ticket();

    [GeneratedRegex("filename=\"?([^\";]+)", RegexOptions.IgnoreCase)]
    private static partial Regex RawFileName();
}

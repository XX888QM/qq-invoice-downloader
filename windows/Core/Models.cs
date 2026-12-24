using System.Security.Cryptography;
using System.Text.Json.Serialization;

namespace QQInvoice;

public sealed record Credentials(string Email, string AuthCode);

public sealed record MailAttachment(string Filename, string MimeType, byte[] Data);

public sealed record MailLink(Uri Url, string Label = "", string ContextHint = "");

public sealed record ParsedMail(
    uint Uid,
    string Subject,
    string From,
    string Date,
    DateTimeOffset? ReceivedAt,
    string BodyText,
    IReadOnlyList<MailAttachment> Attachments,
    IReadOnlyList<MailLink> Links);

public enum ResourceKind { PdfAttachment, FileAttachment, InvoiceLink, ArchiveLink, WebEntry }

public enum DownloadState { Idle, Downloading, Saved, Failed }

public sealed class Resource
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public uint Uid { get; set; }
    public string Subject { get; set; } = "";
    public string From { get; set; } = "";
    public string Date { get; set; } = "";
    public DateTimeOffset? ReceivedAt { get; set; }
    public ResourceKind Kind { get; set; }
    public string Name { get; set; } = "";
    public string? Amount { get; set; }
    public Uri? Url { get; set; }
    public string? ContentHash { get; set; }
    public List<Resource> Alternates { get; set; } = [];

    [JsonIgnore] public byte[]? Data { get; set; }
    [JsonIgnore] public DownloadState Status { get; set; }
    [JsonIgnore] public string? SavedPath { get; set; }

    [JsonIgnore] public bool IsAttachment => Kind is ResourceKind.PdfAttachment or ResourceKind.FileAttachment;
    [JsonIgnore] public string? ResolvedHash => ContentHash ?? (Data is null ? null : Hash(Data));
    [JsonIgnore] public bool RequiresWeChat => Kind == ResourceKind.WebEntry && IsWeChatUrl(Url);
    [JsonIgnore] public string Merchant => MailSender.DisplayName(From);

    [JsonIgnore]
    public string KindLabel => Kind switch
    {
        ResourceKind.PdfAttachment => "PDF附件",
        ResourceKind.FileAttachment => "附件",
        ResourceKind.InvoiceLink => "发票链接",
        ResourceKind.ArchiveLink => "压缩包链接",
        _ => "网页入口"
    };

    public static string Hash(byte[] data) => Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    public static bool IsWeChatUrl(Uri? url) =>
        url is { IsAbsoluteUri: true }
        && url.Scheme is "http" or "https"
        && url.Host is "wxmpurl.cn" or "wxaurl.cn";
}

public sealed record ScanProgress(
    int Scanned,
    int Total,
    int Found,
    string CurrentSubject,
    int Skipped,
    int Failed,
    List<Resource>? Results);

public static class MailSender
{
    private const string Unknown = "未知发件人";

    public static string DisplayName(string header)
    {
        var trimmed = header.Trim();
        if (trimmed.Length == 0) return Unknown;
        var open = trimmed.LastIndexOf('<');
        if (open < 0) return LocalPart(trimmed);
        var name = trimmed[..open].Trim().Trim('"', '\'');
        if (name.Length > 0) return name;
        var rest = trimmed[(open + 1)..];
        var close = rest.IndexOf('>');
        return LocalPart(close < 0 ? rest : rest[..close]);
    }

    private static string LocalPart(string address)
    {
        var value = address.Trim();
        var at = value.IndexOf('@');
        if (at < 0) return value.Length == 0 ? Unknown : value;
        return at == 0 ? value[1..] : value[..at];
    }
}

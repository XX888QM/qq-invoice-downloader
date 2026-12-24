using System.Text;
using System.Text.RegularExpressions;
using MimeKit;

namespace QQInvoice;

public static partial class MailParser
{
    private static readonly ParserOptions Options = CreateOptions();

    private static ParserOptions CreateOptions()
    {
        var options = ParserOptions.Default.Clone();
        options.CharsetEncoding = TextDecoding.Gb18030;
        return options;
    }

    public static ParsedMail Parse(uint uid, Stream stream, DateTimeOffset? receivedAt = null)
    {
        using var message = MimeMessage.Load(Options, stream);
        var body = new StringBuilder();
        var html = new StringBuilder();
        var attachments = new List<MailAttachment>();

        var parts = message.BodyParts.OfType<MimePart>().ToList();
        foreach (var part in parts)
        {
            var mime = part.ContentType.MimeType.ToLowerInvariant();
            var data = Content(part);
            var name = part.FileName;
            if (name != null || mime == "application/pdf" || part.IsAttachment)
            {
                attachments.Add(new MailAttachment(string.IsNullOrEmpty(name) ? UnnamedName(mime, data) : name, mime, data));
                continue;
            }
            if (!mime.StartsWith("text/", StringComparison.Ordinal)) continue;
            var text = TextDecoding.Decode(data, part.ContentType.Charset);
            if (mime == "text/html")
            {
                html.Append('\n').Append(text);
                body.Append('\n').Append(StripHtml(text));
            }
            else
            {
                body.Append('\n').Append(text);
            }
        }

        var bodyText = body.ToString();
        var date = message.Headers[HeaderId.Date] ?? "";
        return new ParsedMail(
            uid,
            (message.Subject ?? "").Trim(),
            (message.Headers[HeaderId.From] ?? "").Trim(),
            date,
            receivedAt ?? (message.Date == DateTimeOffset.MinValue ? null : message.Date),
            bodyText,
            attachments,
            LinkExtractor.Extract(bodyText + "\n" + html));
    }

    private static byte[] Content(MimePart part)
    {
        if (part.Content is null) return [];
        using var buffer = new MemoryStream();
        part.Content.DecodeTo(buffer);
        return buffer.ToArray();
    }

    private static string UnnamedName(string mime, byte[] data)
    {
        var isPdf = mime.Contains("pdf") || data.AsSpan().StartsWith("%PDF-"u8);
        var extension = isPdf ? "pdf" : new[] { "ofd", "zip" }.FirstOrDefault(mime.Contains);
        return $"mail-{Guid.NewGuid()}" + (extension is null ? "" : "." + extension);
    }

    private static string StripHtml(string html)
    {
        var text = Tag().Replace(ScriptOrStyle().Replace(html, " "), " ");
        return Whitespace().Replace(LinkExtractor.DecodeEntities(text), " ").Trim();
    }

    [GeneratedRegex(@"<(script|style)[^>]*>.*?</\1>", RegexOptions.IgnoreCase | RegexOptions.Singleline)]
    private static partial Regex ScriptOrStyle();

    [GeneratedRegex("<[^>]+>", RegexOptions.Singleline)]
    private static partial Regex Tag();

    [GeneratedRegex(@"\s+")]
    private static partial Regex Whitespace();
}

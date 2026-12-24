using System.Globalization;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;
using UglyToad.PdfPig;

namespace QQInvoice;

public static partial class Classifier
{
    private static readonly string[] InvoiceKeywords =
    [
        "发票", "电子发票", "数电票", "全电", "开票", "票据", "凭证", "报销凭证", "行程单", "增值税", "税务",
        "invoice", "fapiao", "dzfp"
    ];

    private static readonly string[] LinkKeywords = ["invoice", "fapiao", "dzfp", "fpdm", "fphm", "einvoice", "发票"];
    private static readonly string[] HelpWords = ["如何", "怎么", "怎样", "说明", "教程", "指南", "帮助", "阅读器", "常见问题"];
    private static readonly string[] EntryWords = ["发票", "凭证", "报销", "票据", "行程单"];

    public static List<Resource> Resources(ParsedMail mail)
    {
        var looksLikeInvoice = IsInvoiceMail(mail);
        var resources = new List<Resource>();
        var seen = new HashSet<string>(StringComparer.Ordinal);

        Resource Make(ResourceKind kind, string name) => new()
        {
            Uid = mail.Uid,
            Subject = mail.Subject,
            From = mail.From,
            Date = mail.Date,
            ReceivedAt = mail.ReceivedAt,
            Kind = kind,
            Name = name
        };

        var candidates = looksLikeInvoice
            ? mail.Attachments.Where(a => !a.Filename.Contains("收费标准说明")).ToList()
            : [];
        var pdfs = candidates.Where(IsPdf).ToList();
        var documents = pdfs.Count == 0 ? candidates.Where(a => HasExtension(a, ".ofd")).ToList() : pdfs;
        var archives = candidates.Where(a => !IsPdf(a) && HasExtension(a, ".zip"));
        foreach (var attachment in documents.Concat(archives))
        {
            var resource = Make(IsPdf(attachment) ? ResourceKind.PdfAttachment : ResourceKind.FileAttachment, attachment.Filename);
            resource.Amount = AmountFrom(attachment);
            resource.Data = attachment.Data;
            resource.ContentHash = Resource.Hash(attachment.Data);
            resources.Add(resource);
        }

        void AddLinks(Func<MailLink, bool> matches, bool skipXml, Func<MailLink, ResourceKind> kind, Func<MailLink, string> name)
        {
            foreach (var link in mail.Links)
            {
                if (!matches(link) || !(looksLikeInvoice || IsInvoiceLink(link))) continue;
                if (skipXml && IsXmlOnly(link)) continue;
                if (!seen.Add(link.Url.AbsoluteUri)) continue;
                var resource = Make(kind(link), name(link));
                if (Resource.IsWeChatUrl(link.Url)) resource.Kind = ResourceKind.WebEntry;
                resource.Url = link.Url;
                resources.Add(resource);
            }
        }

        AddLinks(link => IsPdfLink(link) || PathOf(link.Url).EndsWith(".ofd"), true, _ => ResourceKind.InvoiceLink, LinkName);
        AddLinks(IsArchiveLink, false, _ => ResourceKind.ArchiveLink, ArchiveName);
        AddLinks(IsWebEntry, true,
            link => link.Url.Host == "nnfp.jss.com.cn" ? ResourceKind.InvoiceLink : ResourceKind.WebEntry, LinkName);

        if (MailAmount(mail) is { } amount) Assign(amount, resources);
        return resources;
    }

    private static void Assign(string amount, List<Resource> resources)
    {
        static int Rank(Resource r) => r.Kind switch
        {
            ResourceKind.PdfAttachment => 0,
            ResourceKind.FileAttachment => r.Name.EndsWith(".ofd", StringComparison.OrdinalIgnoreCase) ? 0 : 2,
            ResourceKind.InvoiceLink => 1,
            ResourceKind.ArchiveLink => 2,
            _ => 3
        };

        var rows = Normalizer.Normalize(resources.Select(Normalizer.Copy).ToList());
        if (rows.Count == 0) return;
        var best = rows.Min(Rank);
        var candidates = rows.Where(r => Rank(r) == best).ToList();
        var owner = candidates[0];
        if (candidates.Count != 1 && owner.Kind != ResourceKind.WebEntry) return;
        var ids = owner.Alternates.Select(a => a.Id).Append(owner.Id).ToHashSet();
        foreach (var resource in resources.Where(r => ids.Contains(r.Id))) resource.Amount ??= amount;
    }

    public static bool IsInvoiceMail(ParsedMail mail)
    {
        var haystack = string.Join(' ', mail.Subject, mail.From, mail.BodyText,
            string.Join(' ', mail.Attachments.Select(a => a.Filename)));
        return MentionsInvoice(haystack) || MentionsInvoice(string.Join(' ', mail.Attachments.Select(TextOf)));
    }

    private static bool MentionsInvoice(string text)
    {
        var lower = text.ToLowerInvariant();
        return InvoiceKeywords.Any(lower.Contains) || ShortKeyword().IsMatch(lower);
    }

    public static string? AmountFrom(MailAttachment attachment) =>
        FirstAmount(attachment.Filename + " " + TextOf(attachment), true);

    public static string? AmountFromFile(string path)
    {
        try
        {
            if (Path.GetExtension(path).Equals(".zip", StringComparison.OrdinalIgnoreCase)) return AmountFromZip(path);
            var mime = Path.GetExtension(path).Equals(".pdf", StringComparison.OrdinalIgnoreCase)
                ? "application/pdf"
                : "application/octet-stream";
            return AmountFrom(new MailAttachment(Path.GetFileName(path), mime, File.ReadAllBytes(path)));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException)
        {
            return null;
        }
    }

    private static string? AmountFromZip(string path)
    {
        using var archive = ZipFile.OpenRead(path);
        var total = 0m;
        var found = false;
        foreach (var entry in archive.Entries)
        {
            if (!entry.Name.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase) || entry.Length > 50_000_000) continue;
            using var stream = entry.Open();
            using var buffer = new MemoryStream();
            stream.CopyTo(buffer);
            var amount = AmountFrom(new MailAttachment("invoice.pdf", "application/pdf", buffer.ToArray()));
            if (amount is null || !decimal.TryParse(amount, NumberStyles.Number | NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var value)) continue;
            total += value;
            found = true;
        }
        return found ? total.ToString("F2", CultureInfo.InvariantCulture) : null;
    }

    private static string? MailAmount(ParsedMail mail)
    {
        var parts = new[] { mail.Subject, mail.BodyText, string.Join(' ', mail.Attachments.Select(a => a.Filename)) }
            .Concat(mail.Attachments.Select(TextOf));
        return FirstAmount(string.Join(' ', parts), false);
    }

    private static string? FirstAmount(string text, bool allowBareCurrency)
    {
        var patterns = new List<Regex> { TaggedAmount(), TotalWithCurrency(), LabelledAmount() };
        if (allowBareCurrency) patterns.Add(BareAmount());
        foreach (var pattern in patterns)
        {
            var match = pattern.Match(text);
            if (!match.Success) continue;
            var group = match.Groups[1];
            var cleaned = group.Value.Replace(",", "");
            var amount = decimal.TryParse(cleaned, NumberStyles.Number, CultureInfo.InvariantCulture, out var value)
                ? value.ToString("F2", CultureInfo.InvariantCulture)
                : cleaned;
            var start = Math.Max(0, group.Index - 8);
            return MinusSign().IsMatch(text[start..group.Index]) ? "-" + amount : amount;
        }
        return null;
    }

    private static bool IsPdf(MailAttachment a) =>
        a.MimeType.Contains("pdf", StringComparison.OrdinalIgnoreCase) || HasExtension(a, ".pdf");

    private static bool HasExtension(MailAttachment a, string extension) =>
        a.Filename.EndsWith(extension, StringComparison.OrdinalIgnoreCase);

    private static string TextOf(MailAttachment attachment)
    {
        if (IsPdf(attachment)) return PdfText(attachment.Data);
        var mime = attachment.MimeType.ToLowerInvariant();
        if (!HasExtension(attachment, ".xml") && !mime.Contains("xml") && !mime.Contains("text")) return "";
        var data = attachment.Data;
        if (data.Length >= 2 && data[0] == 0xFF && data[1] == 0xFE) return Encoding.Unicode.GetString(data);
        if (data.Length >= 2 && data[0] == 0xFE && data[1] == 0xFF) return Encoding.BigEndianUnicode.GetString(data);
        return TextDecoding.Decode(data);
    }

    public static string PdfText(byte[] data)
    {
        try
        {
            using var document = PdfDocument.Open(data);
            var text = new StringBuilder();
            foreach (var page in document.GetPages())
            {
                var lines = page.GetWords()
                    .GroupBy(word => Math.Round(word.BoundingBox.Bottom / 4))
                    .OrderByDescending(line => line.Key);
                foreach (var line in lines)
                    text.AppendLine(string.Join(' ', line.OrderBy(word => word.BoundingBox.Left).Select(word => word.Text)));
            }
            return text.ToString();
        }
        catch (Exception)
        {
            return "";
        }
    }

    private static string PathOf(Uri url) => Uri.UnescapeDataString(url.AbsolutePath).ToLowerInvariant();

    private static string LinkText(MailLink link) => (link.Url.AbsoluteUri + " " + link.Label).ToLowerInvariant();

    private static bool IsInvoiceLink(MailLink link) => LinkKeywords.Any(LinkText(link).Contains);

    private static bool IsArchiveLink(MailLink link) => PathOf(link.Url).EndsWith(".zip");

    private static bool IsPdfLink(MailLink link) =>
        LinkText(link).Contains("pdf") && !IsArchiveLink(link) && !IsHelpLink(link);

    private static bool IsHelpLink(MailLink link)
    {
        var path = PathOf(link.Url);
        return !path.EndsWith(".pdf") && !path.EndsWith(".ofd") && HelpWords.Any(link.Label.Contains);
    }

    private static bool IsWebEntry(MailLink link)
    {
        var path = PathOf(link.Url);
        if (path is "" or "/") return false;
        if (link.Url.Host.EndsWith("ctrip.com") && path == "/webapp/nfesdelivery/delivery/detail.html") return false;
        return EntryWords.Any(link.Label.ToLowerInvariant().Contains);
    }

    private static bool IsXmlOnly(MailLink link)
    {
        var text = LinkText(link);
        return !text.Contains("pdf") && text.Contains("xml");
    }

    private static string LastSegment(Uri url)
    {
        var path = Uri.UnescapeDataString(url.AbsolutePath).Trim('/');
        return path.Length == 0 ? "" : path[(path.LastIndexOf('/') + 1)..];
    }

    private static string LinkName(MailLink link)
    {
        if (link.ContextHint.Length > 0)
            return link.Label.Length == 0 ? link.ContextHint : $"{link.ContextHint} {link.Label}";
        if (link.Label.Length > 0) return link.Label;
        var segment = LastSegment(link.Url);
        return segment.Length == 0 ? link.Url.Host : segment;
    }

    private static string ArchiveName(MailLink link)
    {
        if (link.ContextHint.Length > 0) return link.ContextHint;
        var segment = LastSegment(link.Url);
        return segment.Length == 0 ? LinkName(link) : segment;
    }

    [GeneratedRegex("(?<![a-z0-9])(?:vat|ofd)(?![a-z0-9])")]
    private static partial Regex ShortKeyword();

    [GeneratedRegex(@"<[^>]*(?:TaxInclusiveTotalAmount|TotalTaxIncludedAmount|AmountInFigures|TotalAmount|Jshj|价税合计|合计金额|发票金额)[^>]*>\s*[￥¥]?\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)", RegexOptions.IgnoreCase)]
    private static partial Regex TaggedAmount();

    [GeneratedRegex(@"价税合计[\s\S]{0,80}[￥¥]\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)")]
    private static partial Regex TotalWithCurrency();

    [GeneratedRegex(@"(?:发票金额|价税合计小写|价税合计|合计金额|金额小写|小写金额)[^0-9￥¥]{0,16}[￥¥]?\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)")]
    private static partial Regex LabelledAmount();

    [GeneratedRegex(@"[￥¥]\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)")]
    private static partial Regex BareAmount();

    [GeneratedRegex(@"(?:[￥¥]\s*[-－−]\s*|(?:^|[^\p{L}\p{N}_])[-－−](?:[￥¥]\s*)?)$")]
    private static partial Regex MinusSign();
}

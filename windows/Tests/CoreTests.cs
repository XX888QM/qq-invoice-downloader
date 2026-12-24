using System.IO.Compression;
using System.Text;
using UglyToad.PdfPig.Content;
using UglyToad.PdfPig.Core;
using UglyToad.PdfPig.Fonts.Standard14Fonts;
using UglyToad.PdfPig.Writer;

public class CoreTests
{
    private static readonly byte[] Pdf = Encoding.ASCII.GetBytes("%PDF-1.4 test");

    private static ParsedMail Mail(string body = "", List<MailAttachment>? attachments = null, params (string Url, string Label)[] links) =>
        new(1, "电子发票", "示例发票 <invoice@example.com>", "", DateTimeOffset.Parse("2026-07-08T10:00:00+08:00"), body,
            attachments ?? [], links.Select(l => new MailLink(new Uri(l.Url), l.Label)).ToList());

    private static List<Resource> Rows(ParsedMail mail) => Normalizer.Normalize(Classifier.Resources(mail));

    private static ParsedMail Parse(string raw, Encoding? encoding = null)
    {
        TextDecoding.Decode([]);
        using var stream = new MemoryStream((encoding ?? Encoding.UTF8).GetBytes(raw));
        return MailParser.Parse(7, stream);
    }

    private static string Temporary()
    {
        var path = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        Directory.CreateDirectory(path);
        return path;
    }

    [Fact]
    public void ParsesEncodedHeadersAttachmentsAndLinks()
    {
        var subject = "=?UTF-8?B?" + Convert.ToBase64String(Encoding.UTF8.GetBytes("电子发票")) + "?=";
        var mail = Parse($"""
            Subject: {subject}
            From: invoice@example.com
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="b"

            --b
            Content-Type: text/html; charset=utf-8

            <p>价税合计 ¥11.85</p><a href="https://x.com/1.pdf?a=1&amp;b=2">下载PDF</a>
            --b
            Content-Type: application/pdf
            Content-Disposition: attachment; filename*=utf-8''%E5%8F%91%E7%A5%A8.pdf
            Content-Transfer-Encoding: base64

            {Convert.ToBase64String(Pdf)}
            --b--
            """);
        Assert.Equal("电子发票", mail.Subject);
        Assert.Equal("发票.pdf", Assert.Single(mail.Attachments).Filename);
        Assert.Equal("https://x.com/1.pdf?a=1&b=2", Assert.Single(mail.Links).Url.AbsoluteUri);
        var row = Assert.Single(Rows(mail));
        Assert.Equal("11.85", row.Amount);
        Assert.Single(row.Alternates);
    }

    [Fact]
    public void DecodesGbkHeadersAndRareCharacters()
    {
        TextDecoding.Decode([]);
        var body = Convert.ToBase64String(TextDecoding.Gb18030.GetBytes("陶喆的电子发票"));
        var mail = Parse($"Subject: 电子发票\r\nContent-Type: text/plain; charset=gb2312\r\nContent-Transfer-Encoding: base64\r\n\r\n{body}", TextDecoding.Gb18030);
        Assert.Equal("电子发票", mail.Subject);
        Assert.Contains("陶喆", mail.BodyText);
    }

    [Fact]
    public void KeepsSeparateInvoicesAndDoesNotCountTheTotalTwice()
    {
        var rows = Rows(Mail("价税合计 ¥100.00", null, ("https://x.com/1.pdf", "发票1"), ("https://x.com/2.pdf", "发票2")));
        Assert.Equal(2, rows.Count);
        Assert.All(rows, r => Assert.Null(r.Amount));
    }

    [Fact]
    public void CountsOneInvoiceOfferedSeveralWaysOnce()
    {
        var rows = Rows(Mail("价税合计 ¥100.00", [new("a.pdf", "application/pdf", Pdf)],
            ("https://x.com/a.zip", "全部下载"), ("https://x.com/d", "查看发票")));
        Assert.Equal(["100.00"], rows.Select(r => r.Amount).OfType<string>());
        Assert.Equal(ResourceKind.PdfAttachment, rows.Single(r => r.Amount != null).Kind);
    }

    [Fact]
    public void TreatsWeChatLinksAsQrEntries()
    {
        var row = Assert.Single(Rows(Mail("", null, ("https://wxmpurl.cn/testTicket01", "下载PDF发票"))));
        Assert.Equal(ResourceKind.WebEntry, row.Kind);
        Assert.False(Library.IsDownloadable(row));
        Assert.Equal("weixin://dl/business/?t=testTicket01", Downloader.WeChatScheme(row.Url)!.AbsoluteUri);
    }

    [Fact]
    public void IgnoresAttachmentsFromMailThatIsNotAboutInvoices()
    {
        var mail = new ParsedMail(1, "合同", "a@example.com", "", null, "见附件",
            [new("contract.pdf", "application/pdf", Pdf)], []);
        Assert.Empty(Classifier.Resources(mail));
    }

    [Fact]
    public void ReadsAmountFromPdfAndZip()
    {
        var builder = new PdfDocumentBuilder();
        var font = builder.AddStandard14Font(Standard14Font.Helvetica);
        builder.AddPage(PageSize.A4).AddText("Total ¥128.50", 12, new PdfPoint(50, 700), font);
        var pdf = builder.Build();
        var folder = Temporary();
        var zip = Path.Combine(folder, "a.zip");
        using (var archive = ZipFile.Open(zip, ZipArchiveMode.Create))
        {
            foreach (var name in new[] { "1.pdf", "2.pdf" })
            {
                using var stream = archive.CreateEntry(name).Open();
                stream.Write(pdf);
            }
        }
        Assert.Equal("128.50", Classifier.AmountFrom(new("a.pdf", "application/pdf", pdf)));
        Assert.Equal("257.00", Classifier.AmountFromFile(zip));
        Directory.Delete(folder, true);
    }

    [Theory]
    [InlineData("价税合计 ¥-12.00", "-12.00")]
    [InlineData("价税合计（大写）壹佰圆整（小写）¥1,100.00", "1100.00")]
    [InlineData("<TotalTaxIncludedAmount>9.9</TotalTaxIncludedAmount> 价税合计", "9.90")]
    public void ReadsAmountFormats(string text, string expected) =>
        Assert.Equal(expected, Classifier.AmountFrom(new("a.xml", "text/xml", Encoding.UTF8.GetBytes(text))));

    [Fact]
    public async Task SavesFilesWithoutOverwritingOrEscapingTheFolder()
    {
        var folder = Temporary();
        var resource = new Resource { Kind = ResourceKind.PdfAttachment, Name = "..\\..\\CON.pdf", Data = Pdf };
        var first = await Downloader.SaveAsync(resource, folder, default);
        var second = await Downloader.SaveAsync(resource, folder, default);
        Assert.NotEqual(first, second);
        Assert.Equal(folder, Path.GetDirectoryName(first));
        Assert.Equal(folder, Path.GetDirectoryName(second));
        Assert.StartsWith("_", Downloader.Sanitize("con.pdf"));
        Directory.Delete(folder, true);
    }

    [Fact]
    public async Task FollowsOneFileLinkFromAWebEntry()
    {
        var folder = Temporary();
        var resource = new Resource { Kind = ResourceKind.WebEntry, Name = "查看发票", Url = new Uri("https://fp.example.com/view") };
        Task<RemoteFile> Fetch(Uri url, CancellationToken token) => Task.FromResult(url.AbsolutePath == "/view"
            ? new RemoteFile(Encoding.UTF8.GetBytes("<a href=\"/inv/2000000001.pdf\">下载发票</a>"), url, null)
            : new RemoteFile(Pdf, url, null));
        Assert.Equal("2000000001.pdf", Path.GetFileName(await Downloader.SaveAsync(resource, folder, Fetch, default)));
        Task<RemoteFile> Page(Uri url, CancellationToken token) => Task.FromResult(new RemoteFile(Encoding.UTF8.GetBytes("<html></html>"), url, null));
        var error = await Assert.ThrowsAsync<DownloadException>(() => Downloader.SaveAsync(resource, folder, Page, default));
        Assert.Equal(DownloadFailure.NeedsBrowser, error.Failure);
        Directory.Delete(folder, true);
    }

    [Fact]
    public void RepairsMojibakeAndUpgradesHttp()
    {
        var mojibake = Encoding.Latin1.GetString(Encoding.UTF8.GetBytes("发票.zip"));
        Assert.Equal("发票.zip", Downloader.RepairMojibake(mojibake));
        Assert.Equal("https://x.com/a.pdf", Downloader.Secure(new Uri("http://x.com:80/a.pdf")).AbsoluteUri);
    }

    [Fact]
    public void RemembersDownloadsAcrossCacheRestore()
    {
        var folder = Temporary();
        var settingsPath = Path.Combine(folder, "settings.json");
        var saved = Path.Combine(folder, "a.pdf");
        File.WriteAllBytes(saved, Pdf);

        var settings = new Settings { Email = "user@qq.com" };
        var library = new Library(settings);
        library.Merge(Rows(Mail("", [new("a.pdf", "application/pdf", Pdf)])), true);
        Assert.Single(library.Selected);
        library.Remember(library.Resources[0], saved);
        library.Persist();
        settings.Save(settingsPath);

        var restored = new Library(Settings.Load(settingsPath));
        restored.Restore();
        Assert.Equal("已下载", Library.StatusLabel(restored.Resources[0]));
        Assert.Empty(restored.Selected);
        File.Delete(saved);
        Assert.Equal("文件已删除", Library.StatusLabel(restored.Resources[0]));
        Assert.DoesNotContain("%PDF", File.ReadAllText(settingsPath));
        Directory.Delete(folder, true);
    }

    [Fact]
    public void FiltersGroupsAndExportsRows()
    {
        var library = new Library(new Settings());
        library.Merge(Rows(Mail("", [new("=a.pdf", "application/pdf", Pdf)], ("https://x.com/a.zip", "全部下载"))), true);
        Assert.Single(library.Rows());
        library.Expanded.Add(1);
        Assert.Equal(2, library.Rows().Count);
        library.Query = "示例发票";
        Assert.Equal(2, library.Filtered().Count);
        Assert.Contains("\"'=a.pdf\"", library.Csv());
        Assert.Equal("\"-12.00\"", Library.CsvField("-12.00"));
        Assert.Equal("7月8日", Library.DayLabel(library.Resources[0], DateTimeOffset.Parse("2026-12-01T00:00:00+08:00")));
    }

    [Fact]
    public void UsesChinaDatesAndReadsCredentialFiles()
    {
        var library = new Library(new Settings { Range = RangeMode.LastThreeDays });
        var dates = library.Dates(DateTimeOffset.Parse("2026-07-08T20:00:00Z"));
        Assert.Equal((new DateOnly(2026, 7, 7), new DateOnly(2026, 7, 9)), (dates.Start!.Value, dates.End!.Value));
        Assert.Equal(new Credentials("user@qq.com", "abc123"), CredentialsFile.Parse("邮箱 user@qq.com\r\n授权码：abc123\r\n"));
        Assert.Throws<FormatException>(() => CredentialsFile.Parse("user@qq.com"));
    }
}

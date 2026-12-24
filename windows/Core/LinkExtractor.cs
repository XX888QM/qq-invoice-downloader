using System.Globalization;
using System.Text.RegularExpressions;

namespace QQInvoice;

public static partial class LinkExtractor
{
    private sealed record Candidate(string Url, string Label = "", string ContextHint = "");

    private static readonly char[] TrimCharacters = " \n\r\t,.;，。)]}）】>\"'".ToCharArray();

    public static List<MailLink> Extract(string text)
    {
        var decoded = DecodeEntities(text);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var links = new List<MailLink>();
        var candidates = Anchors(decoded)
            .Concat(Hrefs(decoded).Select(url => new Candidate(url)))
            .Concat(BareUrl().Matches(decoded).Select(match => new Candidate(match.Value)));

        foreach (var candidate in candidates)
        {
            if (!Uri.TryCreate(candidate.Url.Trim(TrimCharacters), UriKind.Absolute, out var url)) continue;
            if (url.Scheme is not ("http" or "https") || !seen.Add(url.AbsoluteUri)) continue;
            links.Add(new MailLink(url, candidate.Label, candidate.ContextHint));
        }
        return links;
    }

    public static string DecodeEntities(string text)
    {
        var result = text
            .Replace("&amp;", "&")
            .Replace("&lt;", "<")
            .Replace("&gt;", ">")
            .Replace("&quot;", "\"")
            .Replace("&#39;", "'");

        return NumericEntity().Replace(result, match =>
        {
            var hex = match.Groups[1].Success;
            var digits = hex ? match.Groups[1].Value : match.Groups[2].Value;
            return int.TryParse(digits, hex ? NumberStyles.HexNumber : NumberStyles.Integer, CultureInfo.InvariantCulture, out var value)
                && System.Text.Rune.IsValid(value)
                ? char.ConvertFromUtf32(value)
                : match.Value;
        });
    }

    public static string FirstCapture(Match match) =>
        match.Groups[1].Success ? match.Groups[1].Value
        : match.Groups[2].Success ? match.Groups[2].Value
        : match.Groups[3].Value;

    private static IEnumerable<Candidate> Anchors(string text) =>
        Anchor().Matches(text).Select(match => new Candidate(
            FirstCapture(match),
            PlainText(match.Groups[4].Value),
            BracketBefore(text, match.Index)));

    private static string BracketBefore(string text, int index)
    {
        var start = Math.Max(0, index - 60);
        var match = TrailingBracket().Match(text[start..index]);
        return match.Success ? match.Groups[1].Value.Trim() : "";
    }

    private static IEnumerable<string> Hrefs(string text) => Href().Matches(text).Select(FirstCapture);

    private static string PlainText(string html) =>
        Whitespace().Replace(DecodeEntities(Tag().Replace(html, " ")), " ").Trim();

    [GeneratedRegex("""<a\b[^>]*href\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))[^>]*>(.*?)</a>""", RegexOptions.IgnoreCase | RegexOptions.Singleline)]
    private static partial Regex Anchor();

    [GeneratedRegex("""href\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))""", RegexOptions.IgnoreCase)]
    private static partial Regex Href();

    [GeneratedRegex("""https?://[^\s<>"']+""", RegexOptions.IgnoreCase)]
    private static partial Regex BareUrl();

    [GeneratedRegex(@"&#x([0-9a-fA-F]+);|&#([0-9]+);")]
    private static partial Regex NumericEntity();

    [GeneratedRegex(@"【([^【】]{1,20})】\s*(?:→|:|：)?\s*$")]
    private static partial Regex TrailingBracket();

    [GeneratedRegex("<[^>]+>", RegexOptions.Singleline)]
    private static partial Regex Tag();

    [GeneratedRegex(@"\s+")]
    private static partial Regex Whitespace();
}

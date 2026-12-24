namespace QQInvoice;

public static class Normalizer
{
    public static Resource Copy(Resource r) => new()
    {
        Id = r.Id,
        Uid = r.Uid,
        Subject = r.Subject,
        From = r.From,
        Date = r.Date,
        ReceivedAt = r.ReceivedAt,
        Kind = r.Kind,
        Name = r.Name,
        Amount = r.Amount,
        Url = r.Url,
        Data = r.Data,
        ContentHash = r.ContentHash,
        Status = r.Status,
        SavedPath = r.SavedPath,
        Alternates = r.Alternates.Select(Copy).ToList()
    };

    public static List<Resource> Normalize(IEnumerable<Resource> resources)
    {
        var byKey = new Dictionary<string, Resource>(StringComparer.Ordinal);
        var order = new List<string>();
        foreach (var resource in resources)
        {
            var key = Key(resource);
            if (byKey.TryGetValue(key, out var existing))
            {
                if (IsNewer(resource, existing)) byKey[key] = resource;
            }
            else
            {
                byKey[key] = resource;
                order.Add(key);
            }
        }

        var grouped = order.Select(key => byKey[key])
            .GroupBy(r => r.Uid)
            .SelectMany(group =>
            {
                var options = group.ToList();
                if (options.Count < 2 || options.Any(o => o.Alternates.Count > 0) || !ShouldGroup(options)) return options;
                return SplitByInvoice(options).Select(Fold);
            });
        return Sort(grouped);
    }

    private static Resource Fold(List<Resource> options)
    {
        var sorted = options.OrderBy(FormatRank).Select(Copy).ToList();
        var primary = sorted[0];
        sorted.RemoveAt(0);
        primary.Url ??= sorted.FirstOrDefault(o => o.Url != null)?.Url;
        primary.Alternates = sorted;
        return primary;
    }

    private static List<List<Resource>> SplitByInvoice(List<Resource> options)
    {
        var occurrences = new Dictionary<string, int>(StringComparer.Ordinal);
        var invoices = new List<List<Resource>>();
        foreach (var option in options)
        {
            var index = 0;
            if (option.Kind is ResourceKind.InvoiceLink or ResourceKind.ArchiveLink)
            {
                var signature = Signature(option);
                index = occurrences.GetValueOrDefault(signature);
                occurrences[signature] = index + 1;
            }
            if (index == invoices.Count) invoices.Add([]);
            invoices[index].Add(option);
        }
        return invoices;
    }

    private static string Signature(Resource resource)
    {
        if (resource.Url != null)
        {
            var extension = Path.GetExtension(Uri.UnescapeDataString(resource.Url.AbsolutePath)).ToLowerInvariant();
            if (extension is ".pdf" or ".ofd") return "file:" + extension;
        }
        return (FormatMarker(resource) ?? "") + ":" + new string(resource.Name.Where(char.IsLetter).ToArray());
    }

    private static bool ShouldGroup(List<Resource> resources)
    {
        var files = resources.Count(IsInvoiceFile);
        if (files == 1 && resources.All(r => IsInvoiceFile(r) || r.Kind is ResourceKind.InvoiceLink or ResourceKind.WebEntry))
            return true;
        if (files != 0) return false;
        var formats = resources.Select(FormatMarker).OfType<string>().ToList();
        if (formats.Count == resources.Count && formats.Distinct().Count() > 1) return true;
        return resources.Any(r => r.Kind == ResourceKind.InvoiceLink)
            && resources.All(r => r.Kind is ResourceKind.InvoiceLink or ResourceKind.WebEntry);
    }

    private static bool IsInvoiceFile(Resource r) =>
        r.Kind == ResourceKind.PdfAttachment
        || (r.Kind == ResourceKind.FileAttachment && r.Name.EndsWith(".ofd", StringComparison.OrdinalIgnoreCase));

    private static string? FormatMarker(Resource r)
    {
        var value = (r.Name + " " + (r.Url?.AbsoluteUri ?? "")).ToLowerInvariant();
        return new[] { "pdf", "ofd", "xml" }.FirstOrDefault(value.Contains);
    }

    private static int FormatRank(Resource r)
    {
        if (r.Kind == ResourceKind.PdfAttachment) return 0;
        if (r.Kind == ResourceKind.WebEntry) return r.RequiresWeChat ? 6 : 5;
        var value = (r.Name + " " + (r.Url?.AbsoluteUri ?? "")).ToLowerInvariant();
        if (value.Contains("pdf")) return 1;
        if (value.Contains("ofd")) return 2;
        if (value.Contains("xml")) return 3;
        return 4;
    }

    public static string Key(Resource r)
    {
        if (r.IsAttachment)
            return r.ResolvedHash is { } hash ? "pdf:" + hash : "pdf-name:" + r.Name.ToLowerInvariant();
        var url = r.Url?.AbsoluteUri;
        if (url != null && url.IndexOf('#') is var fragment and >= 0) url = url[..fragment];
        return r.Kind + ":" + (url ?? r.Name).ToLowerInvariant();
    }

    public static List<Resource> Sort(IEnumerable<Resource> resources) =>
        resources
            .OrderByDescending(r => r.ReceivedAt ?? DateTimeOffset.MinValue)
            .ThenByDescending(r => r.Uid)
            .ThenBy(r => r.Name, StringComparer.Ordinal)
            .ToList();

    public static bool IsNewer(Resource a, Resource b)
    {
        var left = a.ReceivedAt ?? DateTimeOffset.MinValue;
        var right = b.ReceivedAt ?? DateTimeOffset.MinValue;
        return left != right ? left > right : a.Uid > b.Uid;
    }
}

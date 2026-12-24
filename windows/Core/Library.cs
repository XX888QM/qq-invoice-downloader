using System.Globalization;
using System.Text;
using System.Text.Json;

namespace QQInvoice;

public enum RangeMode { LastThreeDays, LastMonth, LastThreeMonths, Custom, All }

public enum Bucket { All, Pending, Saved, Failed, Web }

public sealed record Row(Resource Resource, bool IsChild, int SiblingCount, Resource? AlternateOf)
{
    public bool CanExpand => !IsChild && SiblingCount > 1;
}

public sealed class Settings
{
    public string Email { get; set; } = "";
    public bool SignedIn { get; set; }
    public string Folder { get; set; } = "";
    public RangeMode Range { get; set; }
    public DateOnly? CustomStart { get; set; }
    public DateOnly? CustomEnd { get; set; }
    public Dictionary<string, string> Downloads { get; set; } = new(StringComparer.Ordinal);
    public Dictionary<string, List<Resource>> Cache { get; set; } = new(StringComparer.Ordinal);

    public static Settings Load(string path)
    {
        try
        {
            return JsonSerializer.Deserialize<Settings>(File.ReadAllText(path)) ?? new Settings();
        }
        catch (Exception error) when (error is IOException or JsonException or UnauthorizedAccessException)
        {
            return new Settings();
        }
    }

    public void Save(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(this));
        File.Move(temporary, path, true);
    }
}

public sealed class Library(Settings settings)
{
    private static readonly TimeSpan China = TimeSpan.FromHours(8);
    private readonly HashSet<Guid> seen = [];

    public List<Resource> Resources { get; private set; } = [];
    public HashSet<Guid> Selected { get; } = [];
    public HashSet<uint> Expanded { get; } = [];
    public string Query { get; set; } = "";
    public Bucket Filter { get; set; }
    public string? Merchant { get; set; }

    public static DateOnly Today(DateTimeOffset now) => DateOnly.FromDateTime(now.ToOffset(China).DateTime);

    public (DateOnly? Start, DateOnly? End) Dates(DateTimeOffset now)
    {
        var today = Today(now);
        return settings.Range switch
        {
            RangeMode.LastThreeDays => (today.AddDays(-2), today),
            RangeMode.LastMonth => (today.AddMonths(-1), today),
            RangeMode.LastThreeMonths => (today.AddMonths(-3), today),
            RangeMode.Custom => (settings.CustomStart ?? today.AddDays(-2), settings.CustomEnd ?? today),
            _ => (null, null)
        };
    }

    public void Reset()
    {
        Resources = [];
        seen.Clear();
        Selected.Clear();
        Expanded.Clear();
        ClearFilters();
    }

    public void ClearFilters()
    {
        Query = "";
        Filter = Bucket.All;
        Merchant = null;
    }

    public void BeginScan()
    {
        seen.Clear();
        Selected.Clear();
    }

    public void Merge(List<Resource> found, bool final)
    {
        var previous = Resources.ToDictionary(r => r.Id);
        var restored = found.ToList();
        foreach (var resource in restored)
        {
            if (!previous.TryGetValue(resource.Id, out var old)) continue;
            resource.Status = old.Status;
            resource.SavedPath = old.SavedPath;
            resource.Amount ??= old.Amount;
            resource.Data ??= old.Data;
        }
        if (!final)
        {
            var keys = restored.Select(Normalizer.Key).ToHashSet();
            restored = Normalizer.Sort(restored.Concat(Resources.Where(r => !keys.Contains(Normalizer.Key(r)))));
        }
        ApplyHistory(restored);

        var ids = restored.Select(r => r.Id).ToHashSet();
        Selected.IntersectWith(ids);
        foreach (var resource in restored)
            if (seen.Add(resource.Id) && IsDownloadable(resource) && resource.Status != DownloadState.Saved)
                Selected.Add(resource.Id);
        Resources = restored;
    }

    private void ApplyHistory(IEnumerable<Resource> resources)
    {
        foreach (var resource in resources)
        {
            if (settings.Downloads.TryGetValue(Normalizer.Key(resource), out var path))
            {
                resource.Status = DownloadState.Saved;
                resource.SavedPath = path;
            }
            ApplyHistory(resource.Alternates);
        }
    }

    public void Persist()
    {
        if (settings.Email.Length == 0) return;
        settings.Cache[settings.Email.ToLowerInvariant()] = Resources.Select(Normalizer.Copy).ToList();
    }

    public void Restore()
    {
        if (!settings.Cache.TryGetValue(settings.Email.ToLowerInvariant(), out var cached)) return;
        Merge(Normalizer.Normalize(cached.Select(Normalizer.Copy)), true);
    }

    public void Remember(Resource resource, string path)
    {
        resource.Status = DownloadState.Saved;
        resource.SavedPath = path;
        settings.Downloads[Normalizer.Key(resource)] = path;
    }

    public static string? SavedFile(Resource r) =>
        r.Status == DownloadState.Saved && r.SavedPath != null && File.Exists(r.SavedPath) ? r.SavedPath : null;

    public static bool IsDownloadable(Resource r) => !r.RequiresWeChat;

    public static string StatusLabel(Resource r)
    {
        if (r.RequiresWeChat && SavedFile(r) is null) return "扫码取票";
        if (r.Kind == ResourceKind.WebEntry && r.Status == DownloadState.Idle) return "需打开";
        if (r.Status == DownloadState.Saved && SavedFile(r) is null) return "文件已删除";
        return r.Status switch
        {
            DownloadState.Downloading => "下载中",
            DownloadState.Saved => "已下载",
            DownloadState.Failed => "失败",
            _ => "待下载"
        };
    }

    public static string ActionTitle(Resource r)
    {
        if (SavedFile(r) != null) return "打开";
        if (r.RequiresWeChat) return "扫码取票";
        if (r.Status == DownloadState.Saved) return "重新下载";
        if (r.Status == DownloadState.Failed) return "重试";
        return "下载";
    }

    public static Bucket BucketOf(Resource r) => StatusLabel(r) switch
    {
        "需打开" or "扫码取票" => Bucket.Web,
        "已下载" or "文件已删除" => Bucket.Saved,
        "失败" => Bucket.Failed,
        _ => Bucket.Pending
    };

    public int Count(Bucket bucket) => bucket == Bucket.All ? Resources.Count : Resources.Count(r => BucketOf(r) == bucket);

    public List<(string Name, int Count)> Merchants() =>
        Resources.GroupBy(r => r.Merchant)
            .Select(g => (Name: g.Key, Count: g.Count()))
            .OrderByDescending(m => m.Count)
            .ThenBy(m => m.Name, StringComparer.Ordinal)
            .Take(6)
            .ToList();

    public List<Resource> Filtered()
    {
        var query = Query.Trim();
        bool Has(string value) => value.Contains(query, StringComparison.CurrentCultureIgnoreCase);
        return Resources.Where(r =>
            (Filter == Bucket.All || BucketOf(r) == Filter)
            && (Merchant is null || r.Merchant == Merchant)
            && (query.Length == 0 || Has(r.Subject) || Has(r.From) || Has(r.Name)
                || (r.Amount != null && (Has(r.Amount) || Has(Money(Sum([r]))))))).ToList();
    }

    public List<Resource> SelectedVisible() =>
        Filtered().Where(r => IsDownloadable(r) && Selected.Contains(r.Id)).ToList();

    public List<Row> Rows()
    {
        var rows = new List<Row>();
        foreach (var group in Filtered().GroupBy(r => r.Uid))
        {
            var items = group
                .OrderBy(r => r.Kind != ResourceKind.WebEntry ? 0 : r.RequiresWeChat ? 2 : 1)
                .ToList();
            IEnumerable<Row> Alternates(Resource r) => r.Alternates.Select(a => new Row(a, true, 1, r));
            var primary = items[0];
            var children = Alternates(primary)
                .Concat(items.Skip(1).SelectMany(r => Alternates(r).Prepend(new Row(r, true, 1, null))))
                .ToList();
            rows.Add(new Row(primary, false, children.Count + 1, null));
            if (Expanded.Contains(primary.Uid)) rows.AddRange(children);
        }
        return rows;
    }

    public List<Resource> Targets(Row row)
    {
        if (row.AlternateOf != null) return [];
        if (row.CanExpand && !Expanded.Contains(row.Resource.Uid))
            return Filtered().Where(r => r.Uid == row.Resource.Uid && IsDownloadable(r)).ToList();
        return IsDownloadable(row.Resource) ? [row.Resource] : [];
    }

    public void Select(Row row, bool selected)
    {
        foreach (var target in Targets(row))
            if (selected) Selected.Add(target.Id);
            else Selected.Remove(target.Id);
    }

    public static string DayKey(Resource r) =>
        r.ReceivedAt?.ToOffset(China).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) ?? "unknown";

    public static string DayLabel(Resource r, DateTimeOffset now)
    {
        if (r.ReceivedAt is not { } received) return "未知日期";
        var day = DateOnly.FromDateTime(received.ToOffset(China).DateTime);
        var today = Today(now);
        if (day == today) return "今天";
        if (day == today.AddDays(-1)) return "昨天";
        return day.Year == today.Year ? $"{day.Month}月{day.Day}日" : $"{day.Year}年{day.Month}月{day.Day}日";
    }

    public static string Clock(Resource r) =>
        r.ReceivedAt?.ToOffset(China).ToString("HH:mm", CultureInfo.InvariantCulture) ?? "";

    public static decimal Sum(IEnumerable<Resource> resources) =>
        resources.Sum(r => decimal.TryParse(r.Amount, NumberStyles.Number, CultureInfo.InvariantCulture, out var value) ? value : 0m);

    public static string Money(decimal value) =>
        (value < 0 ? "-¥" : "¥") + Math.Abs(value).ToString("N2", CultureInfo.InvariantCulture);

    public string Csv()
    {
        var text = new StringBuilder("日期,发件人,主题,名称,类型,金额,状态,文件路径");
        foreach (var r in Filtered())
        {
            var date = r.ReceivedAt?.ToOffset(China).ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) ?? r.Date;
            var path = r.Status == DownloadState.Saved ? r.SavedPath ?? "" : "";
            string[] fields = [date, r.From, r.Subject, r.Name, r.KindLabel, r.Amount ?? "", StatusLabel(r), path];
            text.Append('\n').AppendJoin(',', fields.Select(CsvField));
        }
        return text.ToString();
    }

    public static string CsvField(string value)
    {
        var first = value.TrimStart().FirstOrDefault();
        var formula = first is '=' or '+' or '-' or '@'
            && !decimal.TryParse(value, NumberStyles.Number, CultureInfo.InvariantCulture, out _);
        return "\"" + (formula ? "'" + value : value).Replace("\"", "\"\"") + "\"";
    }
}

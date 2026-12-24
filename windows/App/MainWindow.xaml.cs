using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Media;
using Microsoft.Win32;

namespace QQInvoice.Desktop;

public partial class MainWindow : Window
{
    private static readonly (Bucket Bucket, string Label)[] Buckets =
    [
        (Bucket.All, "全部"), (Bucket.Pending, "待下载"), (Bucket.Saved, "已下载"), (Bucket.Failed, "失败"), (Bucket.Web, "需打开")
    ];

    private readonly string settingsPath;
    private readonly Settings settings;
    private readonly Library library;
    private readonly CredentialVault vault;
    private readonly bool autoScan;
    private Credentials? credentials;
    private CancellationTokenSource? scanning;
    private CancellationTokenSource? downloading;
    private CancellationTokenSource? prefetching;
    private DateTime lastRefresh;
    private bool updating;

    public MainWindow() : this(
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "QQInvoiceDownloader"), true)
    {
    }

    public MainWindow(string dataFolder, bool autoScan)
    {
        this.autoScan = autoScan;
        settingsPath = Path.Combine(dataFolder, "settings.json");
        settings = Settings.Load(settingsPath);
        if (settings.Folder.Length == 0)
            settings.Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads", "QQ发票");
        library = new Library(settings);
        vault = new CredentialVault(dataFolder);
        InitializeComponent();
        Loaded += (_, _) => Start();
    }

    private void Start()
    {
        updating = true;
        RangeBox.SelectedIndex = (int)settings.Range;
        StartPicker.SelectedDate = settings.CustomStart?.ToDateTime(TimeOnly.MinValue) ?? DateTime.Today.AddDays(-2);
        EndPicker.SelectedDate = settings.CustomEnd?.ToDateTime(TimeOnly.MinValue) ?? DateTime.Today;
        updating = false;
        ShowDatePickers();

        var saved = vault.Load();
        EmailBox.Text = saved?.Email ?? settings.Email;
        CodeBox.Password = saved?.AuthCode ?? "";
        if (saved is null || !settings.SignedIn) return;
        credentials = saved;
        EnterMain();
    }

    private void SignIn_Click(object sender, RoutedEventArgs e)
    {
        var email = EmailBox.Text.Trim();
        var code = CodeBox.Password.Trim();
        if (email.Length == 0 || code.Length == 0)
        {
            LoginMessage.Text = "请先填邮箱和 IMAP 授权码";
            return;
        }
        credentials = new Credentials(email, code);
        if (RememberBox.IsChecked == true) vault.Save(credentials);
        else vault.Delete();
        settings.Email = email;
        settings.SignedIn = true;
        SaveSettings();
        EnterMain();
    }

    private void Import_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog { Filter = "文本文件|*.txt;*.md|所有文件|*.*", Title = "选择保存 QQ 邮箱和 IMAP 授权码的文件" };
        if (dialog.ShowDialog(this) != true) return;
        try
        {
            var imported = CredentialsFile.Parse(File.ReadAllText(dialog.FileName));
            EmailBox.Text = imported.Email;
            CodeBox.Password = imported.AuthCode;
            LoginMessage.Text = "已导入授权码文件";
        }
        catch (Exception error) when (error is FormatException or IOException or UnauthorizedAccessException)
        {
            LoginMessage.Text = error.Message;
        }
    }

    private void EnterMain()
    {
        settings.Email = credentials!.Email;
        LoginPanel.Visibility = Visibility.Collapsed;
        MainPanel.Visibility = Visibility.Visible;
        var parts = credentials.Email.Split('@', 2);
        AccountText.Text = parts.Length == 2 ? $"{parts[0][..Math.Min(3, parts[0].Length)]}***@{parts[1]}" : credentials.Email;
        library.Reset();
        library.Restore();
        Refresh();
        if (autoScan) _ = ScanAsync();
    }

    private void ShowLogin(string message)
    {
        MainPanel.Visibility = Visibility.Collapsed;
        LoginPanel.Visibility = Visibility.Visible;
        LoginMessage.Text = message;
        CodeBox.Password = "";
    }

    private void SwitchAccount_Click(object sender, RoutedEventArgs e)
    {
        scanning?.Cancel();
        downloading?.Cancel();
        prefetching?.Cancel();
        vault.Delete();
        credentials = null;
        settings.SignedIn = false;
        settings.Email = "";
        SaveSettings();
        library.Reset();
        EmailBox.Text = "";
        ShowLogin("请登录 QQ 邮箱授权码");
    }

    private void SaveSettings()
    {
        try
        {
            settings.Save(settingsPath);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            StatusText.Text = "保存设置失败：" + error.Message;
        }
    }

    private void Persist()
    {
        library.Persist();
        SaveSettings();
    }

    private void Range_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (updating) return;
        settings.Range = (RangeMode)RangeBox.SelectedIndex;
        ShowDatePickers();
        SaveSettings();
        StatusText.Text = "时间范围已改，点“扫描”生效";
    }

    private void Date_Changed(object? sender, SelectionChangedEventArgs e)
    {
        if (updating) return;
        settings.CustomStart = StartPicker.SelectedDate is { } start ? DateOnly.FromDateTime(start) : null;
        settings.CustomEnd = EndPicker.SelectedDate is { } end ? DateOnly.FromDateTime(end) : null;
        SaveSettings();
        StatusText.Text = "时间范围已改，点“扫描”生效";
    }

    private void ShowDatePickers()
    {
        var visibility = settings.Range == RangeMode.Custom ? Visibility.Visible : Visibility.Collapsed;
        StartPicker.Visibility = visibility;
        EndPicker.Visibility = visibility;
    }

    private void Scan_Click(object sender, RoutedEventArgs e)
    {
        if (scanning != null) scanning.Cancel();
        else _ = ScanAsync();
    }

    private async Task ScanAsync()
    {
        if (credentials is not { } account || scanning != null) return;
        if (downloading != null)
        {
            StatusText.Text = "请等待下载完成后再扫描";
            return;
        }
        var (start, end) = library.Dates(DateTimeOffset.Now);
        if (start > end)
        {
            StatusText.Text = "开始日期不能晚于结束日期";
            return;
        }

        prefetching?.Cancel();
        using var cancellation = new CancellationTokenSource();
        scanning = cancellation;
        var finished = false;
        ScanProgress? last = null;
        library.BeginScan();
        ScanButton.Content = "停止";
        Progress.Visibility = Visibility.Visible;
        Progress.IsIndeterminate = true;
        StatusText.Text = "正在连接 QQ 邮箱";

        var progress = new Progress<ScanProgress>(update =>
        {
            if (finished || cancellation.IsCancellationRequested) return;
            last = update;
            Progress.IsIndeterminate = false;
            Progress.Maximum = Math.Max(1, update.Total);
            Progress.Value = update.Scanned;
            StatusText.Text = $"已扫描 {update.Scanned}/{update.Total}，找到 {update.Found} 个"
                + (update.CurrentSubject.Length == 0 ? "" : "：" + update.CurrentSubject);
            if (update.Results is null) return;
            library.Merge(update.Results, false);
            if (DateTime.UtcNow - lastRefresh > TimeSpan.FromMilliseconds(500)) Refresh();
        });

        try
        {
            var found = await Task.Run(() => Scanner.ScanAsync(account, start, end, progress, cancellation.Token));
            finished = true;
            if (credentials != account) return;
            library.Merge(found, true);
            Persist();
            var notes = new List<string>();
            if (last is { Failed: > 0 }) notes.Add($"有 {last.Failed} 封邮件没读出来，可以再扫一次");
            if (last is { Skipped: > 0 }) notes.Add($"只扫了最近 {last.Scanned} 封邮件，还有 {last.Skipped} 封更早的没扫，请缩小时间范围分批扫");
            StatusText.Text = $"扫描完成，找到 {library.Resources.Count} 个项目"
                + (notes.Count == 0 ? "" : $"（{string.Join("；", notes)}）");
            NotifyIfInactive();
            _ = PrefetchAsync();
        }
        catch (OperationCanceledException)
        {
            StatusText.Text = "已取消扫描";
        }
        catch (SignInException error)
        {
            if (credentials == account)
            {
                vault.Delete();
                credentials = null;
                settings.SignedIn = false;
                SaveSettings();
                ShowLogin(error.Message);
            }
        }
        catch (Exception error)
        {
            StatusText.Text = "扫描失败，请检查网络后重试：" + error.Message;
        }
        finally
        {
            finished = true;
            scanning = null;
            ScanButton.Content = "扫描";
            Progress.Visibility = Visibility.Collapsed;
            Refresh();
        }
    }

    private async Task PrefetchAsync()
    {
        prefetching?.Cancel();
        var cancellation = new CancellationTokenSource();
        prefetching = cancellation;
        var candidates = library.Resources
            .Where(r => r.Kind == ResourceKind.InvoiceLink && r.Url != null && r.Data is null && r.Amount is null && Library.SavedFile(r) is null)
            .ToList();
        try
        {
            foreach (var batch in candidates.Chunk(4))
            {
                var results = await Task.WhenAll(batch.Select(r => Task.Run(() => Downloader.PreviewAsync(r, cancellation.Token))));
                if (cancellation.IsCancellationRequested) return;
                for (var i = 0; i < batch.Length; i++)
                {
                    if (results[i] is not { } preview) continue;
                    batch[i].Amount ??= preview.Amount;
                    batch[i].Data ??= preview.Data;
                }
                Refresh();
            }
            Persist();
        }
        catch (OperationCanceledException)
        {
        }
    }

    private void DownloadPending_Click(object sender, RoutedEventArgs e) =>
        _ = DownloadAsync(library.Resources.Where(r => Library.BucketOf(r) == Bucket.Pending).ToList());

    private void DownloadSelected_Click(object sender, RoutedEventArgs e) =>
        _ = DownloadAsync(library.SelectedVisible());

    private void StopDownload_Click(object sender, RoutedEventArgs e) => downloading?.Cancel();

    private async Task DownloadAsync(List<Resource> targets)
    {
        if (scanning != null || downloading != null)
        {
            StatusText.Text = scanning != null ? "请等待扫描完成后再下载" : "正在下载，请等这一批完成";
            return;
        }
        targets = targets.Where(Library.IsDownloadable).ToList();
        if (targets.Count == 0)
        {
            StatusText.Text = "请先选择要下载的发票";
            return;
        }

        prefetching?.Cancel();
        using var cancellation = new CancellationTokenSource();
        downloading = cancellation;
        StopButton.Visibility = Visibility.Visible;
        Progress.Visibility = Visibility.Visible;
        Progress.IsIndeterminate = false;
        Progress.Maximum = targets.Count;
        Progress.Value = 0;
        int saved = 0, failed = 0, web = 0;
        var lastError = "";

        foreach (var resource in targets)
        {
            if (cancellation.IsCancellationRequested) break;
            if (Library.SavedFile(resource) is null)
            {
                var previous = resource.Status;
                resource.Status = DownloadState.Downloading;
                StatusText.Text = $"正在下载 {saved + failed + web}/{targets.Count}";
                Refresh();
                try
                {
                    var folder = settings.Folder;
                    var path = await Task.Run(() => Downloader.SaveAsync(resource, folder, cancellation.Token));
                    library.Remember(resource, path);
                    resource.Amount = await Task.Run(() => Classifier.AmountFromFile(path)) ?? resource.Amount;
                    saved++;
                }
                catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
                {
                    resource.Status = previous;
                    break;
                }
                catch (DownloadException error) when (error.Failure == DownloadFailure.NeedsBrowser)
                {
                    resource.Status = DownloadState.Idle;
                    web++;
                }
                catch (Exception error)
                {
                    resource.Status = DownloadState.Failed;
                    lastError = error.Message;
                    failed++;
                }
            }
            else
            {
                saved++;
            }
            if (resource.Status == DownloadState.Saved) library.Selected.Remove(resource.Id);
            Progress.Value = saved + failed + web;
        }

        var stopped = cancellation.IsCancellationRequested;
        downloading = null;
        StopButton.Visibility = Visibility.Collapsed;
        Progress.Visibility = Visibility.Collapsed;
        Persist();
        Refresh();
        StatusText.Text = (stopped ? "已停止下载，成功 " : "下载完成：成功 ") + $"{saved}/{targets.Count}"
            + (failed > 0 ? $"，失败 {failed}：{lastError}" : "")
            + (web > 0 ? $"，{web} 项需打开网页" : "");
        if (!stopped) NotifyIfInactive();
    }

    private void NotifyIfInactive()
    {
        if (!IsActive) System.Media.SystemSounds.Asterisk.Play();
    }

    private void Refresh()
    {
        lastRefresh = DateTime.UtcNow;
        var offset = FindScrollViewer(List)?.VerticalOffset ?? 0;
        var rows = library.Rows();
        var filtered = library.Filtered();
        var now = DateTimeOffset.Now;
        var headers = filtered.GroupBy(Library.DayKey).ToDictionary(
            group => group.Key,
            group => $"{Library.DayLabel(group.First(), now)} · {group.Count()} 项 · {Library.Money(Library.Sum(group))}");

        var items = rows.Select(row =>
        {
            var targets = library.Targets(row);
            return new RowItem
            {
                Row = row,
                DayHeader = headers[Library.DayKey(row.Resource)],
                CanSelect = targets.Count > 0,
                IsChecked = targets.Any(t => library.Selected.Contains(t.Id)),
                ExpandGlyph = library.Expanded.Contains(row.Resource.Uid) ? "▾" : "▸"
            };
        }).ToList();

        var view = new ListCollectionView(items);
        view.GroupDescriptions.Add(new PropertyGroupDescription(nameof(RowItem.DayHeader)));
        List.ItemsSource = view;
        List.UpdateLayout();
        FindScrollViewer(List)?.ScrollToVerticalOffset(offset);

        updating = true;
        StatusList.ItemsSource = Buckets.Select(b => $"{b.Label}（{library.Count(b.Bucket)}）").ToList();
        StatusList.SelectedIndex = Array.FindIndex(Buckets, b => b.Bucket == library.Filter);
        var merchants = library.Merchants();
        MerchantList.ItemsSource = merchants.Select(m => $"{m.Name}（{m.Count}）").Prepend("全部商家").ToList();
        MerchantList.SelectedIndex = library.Merchant is null ? 0 : merchants.FindIndex(m => m.Name == library.Merchant) + 1;
        updating = false;
        UpdateSummary();
    }

    private void UpdateSummary()
    {
        var filtered = library.Filtered();
        var selected = library.SelectedVisible();
        var missing = selected.Count(r => r.Amount is null);
        SummaryText.Text = $"{filtered.Count} 项 · 合计 {Library.Money(Library.Sum(filtered))}"
            + (selected.Count == 0 ? "" : $"　　已选 {selected.Count} 项 · {Library.Money(Library.Sum(selected))}")
            + (missing == 0 ? "" : $"（{missing} 项金额未识别）");
        var downloadable = filtered.Where(Library.IsDownloadable).ToList();
        AllBox.IsChecked = downloadable.Count > 0 && downloadable.All(r => library.Selected.Contains(r.Id));
        SelectedButton.IsEnabled = selected.Count > 0;
    }

    private static ScrollViewer? FindScrollViewer(DependencyObject root)
    {
        if (root is ScrollViewer viewer) return viewer;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            if (FindScrollViewer(VisualTreeHelper.GetChild(root, i)) is { } found) return found;
        return null;
    }

    private void StatusList_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (updating || StatusList.SelectedIndex < 0) return;
        library.Filter = Buckets[StatusList.SelectedIndex].Bucket;
        Refresh();
    }

    private void MerchantList_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (updating || MerchantList.SelectedIndex < 0) return;
        library.Merchant = MerchantList.SelectedIndex == 0 ? null : library.Merchants()[MerchantList.SelectedIndex - 1].Name;
        Refresh();
    }

    private void Search_Changed(object sender, TextChangedEventArgs e)
    {
        library.Query = SearchBox.Text;
        Refresh();
    }

    private void SelectAll_Click(object sender, RoutedEventArgs e)
    {
        var ids = library.Filtered().Where(Library.IsDownloadable).Select(r => r.Id);
        if (AllBox.IsChecked == true) library.Selected.UnionWith(ids);
        else library.Selected.ExceptWith(ids);
        Refresh();
    }

    private static RowItem? ItemOf(object sender) => (sender as FrameworkElement)?.DataContext as RowItem;

    private void Row_Checked(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } item) return;
        library.Select(item.Row, ((CheckBox)sender).IsChecked == true);
        UpdateSummary();
    }

    private void Expand_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } item) return;
        var uid = item.Row.Resource.Uid;
        if (!library.Expanded.Remove(uid)) library.Expanded.Add(uid);
        Refresh();
    }

    private void RowAction_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is not { } item) return;
        var resource = item.Row.Resource;
        if (Library.SavedFile(resource) is { } path) OpenPath(path);
        else if (resource.RequiresWeChat) new QrWindow(resource.Url!) { Owner = this }.ShowDialog();
        else _ = DownloadAsync([resource]);
    }

    private void Web_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender)?.Row.Resource is not { Url: { } url } resource) return;
        if (resource.RequiresWeChat) new QrWindow(url) { Owner = this }.ShowDialog();
        else if (url.Scheme is "http" or "https") Launch(url.AbsoluteUri);
    }

    private void Copy_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender)?.Row.Resource.Url is { } url) StatusText.Text = QrWindow.Copy(url);
    }

    private void Reveal_Click(object sender, RoutedEventArgs e)
    {
        if (ItemOf(sender) is { } item && Library.SavedFile(item.Row.Resource) is { } path)
            Process.Start("explorer.exe", $"/select,\"{path}\"");
    }

    private void OpenPath(string path)
    {
        if (Path.GetExtension(path).ToLowerInvariant() is ".pdf" or ".ofd" or ".zip") Launch(path);
    }

    private void Launch(string target)
    {
        try
        {
            using var process = Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
        }
        catch (Win32Exception error)
        {
            StatusText.Text = "打不开：" + error.Message;
        }
    }

    private void ChooseFolder_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog { InitialDirectory = settings.Folder };
        if (dialog.ShowDialog(this) != true) return;
        settings.Folder = dialog.FolderName;
        SaveSettings();
        StatusText.Text = "保存位置：" + settings.Folder;
    }

    private void OpenFolder_Click(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(settings.Folder);
        Launch(settings.Folder);
    }

    private void Export_Click(object sender, RoutedEventArgs e)
    {
        if (library.Filtered().Count == 0) return;
        var dialog = new SaveFileDialog { FileName = "发票清单.csv", Filter = "CSV|*.csv" };
        if (dialog.ShowDialog(this) != true) return;
        try
        {
            File.WriteAllText(dialog.FileName, library.Csv(), new System.Text.UTF8Encoding(true));
            StatusText.Text = $"已导出 {library.Filtered().Count} 条：{Path.GetFileName(dialog.FileName)}";
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            StatusText.Text = "导出失败：" + error.Message;
        }
    }
}

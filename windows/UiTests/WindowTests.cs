using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

public class WindowTests
{
    [Fact]
    public void RendersSignInAndInvoiceList()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                Run();
            }
            catch (Exception error)
            {
                failure = error;
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.True(failure is null, failure?.ToString());
    }

    private static void Run()
    {
        var shots = Environment.GetEnvironmentVariable("SHOTS") ?? Path.GetTempPath();
        Directory.CreateDirectory(shots);
        var app = new App { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        app.InitializeComponent();

        var empty = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var signIn = new MainWindow(empty, false);
        signIn.Show();
        Capture(signIn, Path.Combine(shots, "signin.png"));
        signIn.Close();

        var data = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var account = new Credentials("user@qq.com", "test-auth-code");
        new CredentialVault(data).Save(account);
        Assert.Equal(account, new CredentialVault(data).Load());
        var settings = new Settings { Email = account.Email, SignedIn = true, Folder = data };
        var library = new Library(settings);
        library.Merge(Samples(), true);
        library.Persist();
        settings.Save(Path.Combine(data, "settings.json"));

        var main = new MainWindow(data, false);
        main.Show();
        Capture(main, Path.Combine(shots, "list.png"));
        var list = (ListView)main.FindName("List");
        Assert.Equal(3, list.Items.Count);
        main.Close();
        new QrWindow(new Uri("https://wxmpurl.cn/testTicket01")).Close();
        Directory.Delete(data, true);
    }

    private static List<Resource> Samples()
    {
        var now = DateTimeOffset.Now;
        Resource Make(uint uid, string from, string subject, string name, ResourceKind kind, string? amount, string? url) => new()
        {
            Uid = uid,
            From = from,
            Subject = subject,
            Name = name,
            Kind = kind,
            Amount = amount,
            Url = url is null ? null : new Uri(url),
            ReceivedAt = now.AddDays(-(int)(3 - uid)),
            Data = url is null ? "%PDF-sample"u8.ToArray() : null
        };
        return Normalizer.Normalize(
        [
            Make(3, "示例出行 <invoice@example.com>", "您的电子发票已开具", "电子发票.pdf", ResourceKind.PdfAttachment, "128.50", null),
            Make(2, "示例餐饮 <invoice@example.com>", "请查收您的数电票", "下载PDF发票", ResourceKind.InvoiceLink, "86.00", "https://example.com/invoice.pdf"),
            Make(1, "示例商店 <invoice@example.com>", "电子发票取票通知", "查看发票", ResourceKind.WebEntry, null, "https://wxmpurl.cn/testTicket01")
        ]);
    }

    private static void Capture(Window window, string path)
    {
        var frame = new DispatcherFrame();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.5) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            frame.Continue = false;
        };
        timer.Start();
        Dispatcher.PushFrame(frame);

        var content = (FrameworkElement)window.Content;
        var size = new Rect(0, 0, content.ActualWidth, content.ActualHeight);
        var visual = new DrawingVisual();
        using (var context = visual.RenderOpen())
        {
            context.DrawRectangle(SystemColors.WindowBrush, null, size);
            context.DrawRectangle(new VisualBrush(content), null, size);
        }
        var bitmap = new RenderTargetBitmap((int)size.Width, (int)size.Height, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        using var stream = File.Create(path);
        encoder.Save(stream);
    }
}

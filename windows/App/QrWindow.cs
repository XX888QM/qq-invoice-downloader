using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;
using QRCoder;

namespace QQInvoice.Desktop;

public sealed class QrWindow : Window
{
    public QrWindow(Uri url)
    {
        Title = "微信扫码取票";
        Width = 380;
        SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.NoResize;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        using var generator = new QRCodeGenerator();
        using var data = generator.CreateQrCode(url.AbsoluteUri, QRCodeGenerator.ECCLevel.M);
        var image = new BitmapImage();
        image.BeginInit();
        image.StreamSource = new MemoryStream(new PngByteQRCode(data).GetGraphic(10));
        image.EndInit();

        var message = new TextBlock
        {
            Text = "请用手机微信扫一扫取票，或复制链接发给“文件传输助手”打开。",
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 12, 0, 12)
        };
        var copy = new Button { Content = "复制链接", HorizontalAlignment = HorizontalAlignment.Center };
        copy.Click += (_, _) => message.Text = Copy(url);

        var panel = new StackPanel { Margin = new Thickness(24) };
        panel.Children.Add(new Image { Source = image, Width = 260, Height = 260 });
        panel.Children.Add(message);
        panel.Children.Add(copy);
        Content = panel;
    }

    public static string Copy(Uri url)
    {
        try
        {
            Clipboard.SetText(url.AbsoluteUri);
            return "已复制链接";
        }
        catch (ExternalException)
        {
            return "复制失败，请再试一次";
        }
    }
}

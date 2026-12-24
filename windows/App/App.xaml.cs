using System.IO;
using System.Windows;

namespace QQInvoice.Desktop;

public partial class App : Application
{
    public App()
    {
        DispatcherUnhandledException += (_, e) =>
        {
            if (e.Exception is not (IOException or UnauthorizedAccessException)) return;
            MessageBox.Show(e.Exception.Message, "QQ发票下载器");
            e.Handled = true;
        };
    }
}

using System.Text.RegularExpressions;

namespace QQInvoice;

public static partial class CredentialsFile
{
    public static Credentials Parse(string text)
    {
        var email = Email().Match(text);
        if (!email.Success) throw new FormatException("授权码文件里没有找到邮箱地址");
        var line = text.Replace('：', ':').Split('\n').FirstOrDefault(l => l.Contains("授权码") && l.Contains(':'));
        var code = line?[(line.IndexOf(':') + 1)..].Trim();
        return string.IsNullOrEmpty(code)
            ? throw new FormatException("授权码文件里没有找到授权码")
            : new Credentials(email.Value, code);
    }

    [GeneratedRegex(@"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}", RegexOptions.IgnoreCase)]
    private static partial Regex Email();
}

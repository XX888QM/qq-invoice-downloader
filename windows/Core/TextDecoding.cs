using System.Text;

namespace QQInvoice;

public static class TextDecoding
{
    public static Encoding Gb18030 { get; }

    static TextDecoding()
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
        Gb18030 = Encoding.GetEncoding("gb18030");
    }

    public static string Decode(byte[] data, string? charset = null)
    {
        if (!string.IsNullOrWhiteSpace(charset))
        {
            var name = charset.Trim();
            try
            {
                var encoding = name.StartsWith("gb", StringComparison.OrdinalIgnoreCase)
                    ? Gb18030
                    : Encoding.GetEncoding(name);
                return encoding.GetString(data);
            }
            catch (ArgumentException)
            {
            }
        }
        return Strict(Encoding.UTF8.CodePage, data) ?? Strict(Gb18030.CodePage, data) ?? Encoding.Latin1.GetString(data);
    }

    public static string? Strict(int codePage, byte[] data)
    {
        try
        {
            return Encoding.GetEncoding(codePage, EncoderFallback.ExceptionFallback, DecoderFallback.ExceptionFallback)
                .GetString(data);
        }
        catch (DecoderFallbackException)
        {
            return null;
        }
    }
}

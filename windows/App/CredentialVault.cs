using System.IO;
using System.Security.Cryptography;
using System.Text.Json;

namespace QQInvoice.Desktop;

public sealed class CredentialVault(string folder)
{
    private readonly string path = Path.Combine(folder, "credentials.bin");

    public void Save(Credentials credentials)
    {
        Directory.CreateDirectory(folder);
        var data = ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(credentials), null, DataProtectionScope.CurrentUser);
        File.WriteAllBytes(path, data);
    }

    public Credentials? Load()
    {
        try
        {
            if (!File.Exists(path)) return null;
            var data = ProtectedData.Unprotect(File.ReadAllBytes(path), null, DataProtectionScope.CurrentUser);
            return JsonSerializer.Deserialize<Credentials>(data);
        }
        catch (Exception error) when (error is CryptographicException or IOException or JsonException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    public void Delete()
    {
        if (File.Exists(path)) File.Delete(path);
    }
}

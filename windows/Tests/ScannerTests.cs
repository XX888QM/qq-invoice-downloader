using System.Net;
using System.Net.Sockets;
using System.Text;
using MailKit.Security;

public class ScannerTests
{
    private sealed class FakeMailbox : IDisposable
    {
        private readonly TcpListener listener = new(IPAddress.Loopback, 0);
        private int drops = 1;

        public List<string> Commands { get; } = [];
        public MailServer Server { get; }

        public FakeMailbox()
        {
            listener.Start();
            Server = new MailServer("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port, SecureSocketOptions.None);
            _ = AcceptAsync();
        }

        public void Dispose() => listener.Stop();

        private async Task AcceptAsync()
        {
            try
            {
                while (true) _ = ServeAsync(await listener.AcceptTcpClientAsync());
            }
            catch (Exception error) when (error is SocketException or ObjectDisposedException)
            {
            }
        }

        private async Task ServeAsync(TcpClient client)
        {
            using var connection = client;
            var stream = client.GetStream();
            using var reader = new StreamReader(stream, Encoding.ASCII);
            Task Send(string text) => stream.WriteAsync(Encoding.ASCII.GetBytes(text + "\r\n")).AsTask();
            try
            {
                await Send("* OK [CAPABILITY IMAP4rev1] ready");
                while (await reader.ReadLineAsync() is { } line)
                {
                    var parts = line.Split(' ', 2);
                    var (tag, command) = (parts[0], parts[1]);
                    lock (Commands) Commands.Add(command);
                    if (command.StartsWith("LOGIN") && !command.Contains("right-code"))
                    {
                        await Send($"{tag} NO [AUTHENTICATIONFAILED] Login fail");
                        continue;
                    }
                    if (command.StartsWith("CAPABILITY")) await Send("* CAPABILITY IMAP4rev1");
                    else if (command.StartsWith("LIST \"\" \"\"")) await Send("* LIST (\\Noselect) \"/\" \"\"");
                    else if (command.StartsWith("LIST")) await Send("* LIST () \"/\" \"INBOX\"");
                    else if (command.StartsWith("EXAMINE"))
                        await Send("* FLAGS (\\Seen)\r\n* 2 EXISTS\r\n* 0 RECENT\r\n* OK [UIDVALIDITY 1] ok\r\n* OK [UIDNEXT 3] ok");
                    else if (command.StartsWith("UID SEARCH")) await Send("* SEARCH 1 2");
                    else if (command.StartsWith("UID FETCH") && command.Contains("INTERNALDATE"))
                        await Send("* 1 FETCH (UID 1 INTERNALDATE \"07-Jul-2026 10:00:00 +0800\")\r\n* 2 FETCH (UID 2 INTERNALDATE \"08-Jul-2026 10:00:00 +0800\")");
                    else if (command.StartsWith("UID FETCH"))
                    {
                        var uid = int.Parse(command.Split(' ')[2]);
                        if (uid == 1 && Interlocked.Decrement(ref drops) >= 0) return;
                        var message = $"Subject: invoice {uid}\r\nContent-Type: text/html\r\n\r\n<a href=\"https://x.com/{uid}.pdf\">invoice pdf</a>\r\n";
                        await Send($"* {uid} FETCH (UID {uid} BODY[] {{{message.Length}}}\r\n{message})");
                    }
                    await Send($"{tag} OK {(command.StartsWith("EXAMINE") ? "[READ-ONLY] " : "")}done");
                }
            }
            catch (IOException)
            {
            }
        }
    }

    private sealed class Sink : IProgress<ScanProgress>
    {
        public List<ScanProgress> Updates { get; } = [];
        public void Report(ScanProgress value) => Updates.Add(value);
    }

    [Fact]
    public async Task ScansReadOnlyByDateAndRecoversFromADroppedConnection()
    {
        using var mailbox = new FakeMailbox();
        var sink = new Sink();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var found = await Scanner.ScanAsync(new Credentials("user@qq.com", "right-code"),
            new DateOnly(2026, 7, 7), new DateOnly(2026, 7, 9), sink, timeout.Token, mailbox.Server);
        Assert.Equal([2u, 1u], found.Select(r => r.Uid));
        Assert.Equal(0, sink.Updates[^1].Failed);
        Assert.Equal(2, sink.Updates[^1].Scanned);
        lock (mailbox.Commands)
        {
            Assert.Contains(mailbox.Commands, c => c.Contains("SINCE 7-Jul-2026") && c.Contains("BEFORE 10-Jul-2026"));
            Assert.DoesNotContain(mailbox.Commands, c => c.StartsWith("SELECT"));
            Assert.Contains(mailbox.Commands, c => c.Contains("BODY.PEEK[]"));
        }
    }

    [Fact]
    public async Task ReportsAWrongAuthorizationCode()
    {
        using var mailbox = new FakeMailbox();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        await Assert.ThrowsAsync<SignInException>(() => Scanner.ScanAsync(new Credentials("user@qq.com", "wrong"),
            null, null, new Sink(), timeout.Token, mailbox.Server));
    }
}

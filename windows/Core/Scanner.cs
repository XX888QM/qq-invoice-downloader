using System.Globalization;
using System.Net.Sockets;
using MailKit;
using MailKit.Net.Imap;
using MailKit.Search;
using MailKit.Security;

namespace QQInvoice;

public sealed record MailServer(string Host, int Port, SecureSocketOptions Security)
{
    public static MailServer QQ { get; } = new("imap.qq.com", 993, SecureSocketOptions.SslOnConnect);
}

public sealed class SignInException(Exception inner) : Exception("QQ 邮箱授权码不对或已失效，请重新获取授权码登录", inner);

public static class Scanner
{
    public const int MessageLimit = 2000;
    private const int Connections = 4;
    private const int MaxReconnects = 5;

    public static async Task<List<Resource>> ScanAsync(
        Credentials credentials,
        DateOnly? start,
        DateOnly? end,
        IProgress<ScanProgress> progress,
        CancellationToken token,
        MailServer? server = null)
    {
        server ??= MailServer.QQ;
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        var clients = new List<ImapClient>();
        try
        {
            for (var i = 0; i < Connections; i++) clients.Add(await ConnectAsync(server, credentials, stop.Token));

            var all = (await clients[0].Inbox.SearchAsync(Query(start, end), stop.Token)).Reverse().ToList();
            var uids = all.Take(MessageLimit).ToList();
            var received = new Dictionary<UniqueId, DateTimeOffset>();
            if (uids.Count > 0)
            {
                var items = MessageSummaryItems.UniqueId | MessageSummaryItems.InternalDate;
                foreach (var summary in await clients[0].Inbox.FetchAsync(uids, items, stop.Token))
                    if (summary.InternalDate is { } date) received[summary.UniqueId] = date;
            }

            var gate = new object();
            var collected = new Dictionary<string, Resource>(StringComparer.Ordinal);
            var order = new List<string>();
            var scanned = 0;
            var failed = 0;
            Exception? failure = null;

            List<Resource> Snapshot() => Normalizer.Normalize(order.Select(key => Normalizer.Copy(collected[key])));

            void Record(string subject, List<Resource>? found)
            {
                lock (gate)
                {
                    var changed = false;
                    if (found is null) failed++;
                    foreach (var resource in found ?? [])
                    {
                        var key = Normalizer.Key(resource);
                        if (!collected.TryGetValue(key, out var existing))
                        {
                            collected[key] = resource;
                            order.Add(key);
                            changed = true;
                        }
                        else if (Normalizer.IsNewer(resource, existing))
                        {
                            collected[key] = resource;
                            changed = true;
                        }
                    }
                    scanned++;
                    progress.Report(new ScanProgress(scanned, uids.Count, collected.Count, subject,
                        all.Count - uids.Count, failed, changed ? Snapshot() : null));
                }
            }

            async Task WorkAsync(int slot)
            {
                var reconnects = 0;
                for (var index = slot; index < uids.Count; index += Connections)
                {
                    var uid = uids[index];
                    ParsedMail? mail = null;
                    for (var attempt = 0; attempt < 2 && mail is null; attempt++)
                    {
                        stop.Token.ThrowIfCancellationRequested();
                        try
                        {
                            using var stream = await clients[slot].Inbox.GetStreamAsync(uid, string.Empty, stop.Token);
                            mail = MailParser.Parse(uid.Id, stream, received.TryGetValue(uid, out var date) ? date : null);
                        }
                        catch (Exception error) when (IsConnectionError(error))
                        {
                            if (++reconnects > MaxReconnects) throw new IOException("连接反复中断", error);
                            clients[slot].Dispose();
                            try
                            {
                                clients[slot] = await ConnectAsync(server, credentials, stop.Token);
                            }
                            catch (SignInException rejected)
                            {
                                throw new IOException("邮箱服务器暂时拒绝登录，请稍后再试", rejected);
                            }
                        }
                        catch (Exception error) when (error is ImapCommandException or MessageNotFoundException or FormatException or ArgumentException)
                        {
                            break;
                        }
                    }
                    Record(mail?.Subject ?? "", mail is null ? null : Classifier.Resources(mail));
                }
            }

            var workers = Enumerable.Range(0, Connections).Select(slot => Task.Run(async () =>
            {
                try
                {
                    await WorkAsync(slot);
                }
                catch (Exception error)
                {
                    lock (gate)
                    {
                        if (!stop.IsCancellationRequested) failure ??= error;
                    }
                    stop.Cancel();
                    throw;
                }
            })).ToArray();

            try
            {
                await Task.WhenAll(workers);
            }
            catch when (failure != null)
            {
                System.Runtime.ExceptionServices.ExceptionDispatchInfo.Throw(failure);
            }
            token.ThrowIfCancellationRequested();
            return Snapshot();
        }
        finally
        {
            foreach (var client in clients) client.Dispose();
        }
    }

    private static bool IsConnectionError(Exception error) =>
        error is IOException or SocketException or TimeoutException or ImapProtocolException
            or ServiceNotConnectedException or ServiceNotAuthenticatedException or FolderNotOpenException;

    private static async Task<ImapClient> ConnectAsync(MailServer server, Credentials credentials, CancellationToken token)
    {
        var client = new ImapClient { Timeout = 60_000 };
        try
        {
            await client.ConnectAsync(server.Host, server.Port, server.Security, token);
            try
            {
                await client.AuthenticateAsync(credentials.Email, credentials.AuthCode, token);
            }
            catch (AuthenticationException error)
            {
                throw new SignInException(error);
            }
            await client.Inbox.OpenAsync(FolderAccess.ReadOnly, token);
            return client;
        }
        catch
        {
            client.Dispose();
            throw;
        }
    }

    public static SearchQuery Query(DateOnly? start, DateOnly? end)
    {
        SearchQuery query = SearchQuery.All;
        if (start is { } from) query = query.And(SearchQuery.DeliveredAfter(from.ToDateTime(TimeOnly.MinValue)));
        if (end is { } to) query = query.And(SearchQuery.DeliveredBefore(to.AddDays(1).ToDateTime(TimeOnly.MinValue)));
        return query;
    }
}

import Foundation

public enum InvoiceScanService {
    // 实测 8 路并发登录也能成功，但只验证了瞬时并发、没测持续几分钟的负载，
    // 4 路已经把 24 分钟压到约 6 分钟，留倍量余地不去顶测过的上限。想更快就改这一个数字。
    private static let connectionCount = 4

    private static let maxReconnects = 5

    // 每封邮件都要整封正文（含附件）拉进内存，"全部"模式下几万封会把时间和内存吃光。
    // 单次只扫最新的这么多封，跳过的数量透出到 ScanProgress.skipped，不静默丢。
    public static let messageLimit = 2000

    public static func scan(
        credentials: MailCredentials,
        dateRange: MailDateRange = MailDateRange(),
        cancellation: ScanCancellationToken = ScanCancellationToken(),
        messageLimit: Int = messageLimit,
        progress: @escaping (ScanProgress) async -> Void
    ) async throws -> [InvoiceResource] {
        var clients: [IMAPClient] = []
        defer { for client in clients { cancellation.detach(client); client.logout() } }

        for _ in 0..<connectionCount {
            clients.append(try connect(credentials, cancellation))
        }

        try cancellation.checkCancellation()
        // reversed() 后是新邮件在前，所以截断丢掉的都是更早的邮件。
        let allUIDs = Array(try clients[0].fetchUIDs(in: dateRange).reversed())
        let uids = Array(allUIDs.prefix(max(messageLimit, 0)))
        let skipped = allUIDs.count - uids.count
        let total = uids.count

        // 按 uid 轮询分配（不是连续切片），避免大附件邮件恰好扎堆在同一个连接里。
        var chunks = Array(repeating: [Int](), count: clients.count)
        for (index, uid) in uids.enumerated() {
            chunks[index % clients.count].append(uid)
        }

        typealias FetchResult = (uid: Int, subject: String, resources: [InvoiceResource]?)
        let stream = AsyncStream<FetchResult>.makeStream()

        let producer = Task { [clients, chunks, stream, cancellation] in
            defer { stream.continuation.finish() }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (client, chunk) in zip(clients, chunks) {
                    group.addTask {
                        var client = client
                        var connections = [client]
                        defer { for extra in connections.dropFirst() { cancellation.detach(extra); extra.logout() } }
                        do {
                            for uid in chunk {
                                try cancellation.checkCancellation()
                                let raw = try fetchMail(client: &client, reconnect: {
                                    // 上限防止服务器一直踢人时反复登录，被 QQ 邮箱当成异常账号。
                                    guard connections.count <= maxReconnects else {
                                        throw IMAPError.connectionFailed("连接反复中断")
                                    }
                                    connections.last?.close()
                                    do {
                                        connections.append(try connect(credentials, cancellation))
                                    } catch IMAPError.commandFailed(let message) {
                                        // 刚才还能登录，现在被拒多半是限流；不能当成授权码失效去清用户的登录信息。
                                        throw IMAPError.connectionFailed(message)
                                    }
                                    return connections[connections.count - 1]
                                }, fetch: { try $0.fetchMessage(uid: uid) })
                                try cancellation.checkCancellation()
                                guard let raw else {
                                    stream.continuation.yield((uid, "", nil))
                                    continue
                                }
                                let mail = MIMEParser.parse(uid: uid, data: raw.data, receivedAt: raw.receivedAt)
                                stream.continuation.yield((uid, mail.subject, InvoiceClassifier.resources(from: mail)))
                            }
                        } catch {
                            // 走到这里说明重连也救不回来：整体取消，强制关掉其它连接可能阻塞的 socket，避免陪等到超时。
                            cancellation.cancel(dueTo: error)
                            throw error
                        }
                    }
                }
                try await group.waitForAll()
            }
        }

        // 判重/计数/进度回调完全保持单线程——只在这一个消费循环里跑，worker 只往 stream 里丢不可变结果。
        var resourcesByKey: [String: InvoiceResource] = [:]
        // 记住邮件内的先后顺序：一封多票时归一化要靠它配对格式。
        var order: [String] = []
        var scanned = 0
        var failed = 0
        for await (_, subject, found) in stream.stream {
            var changed = false
            if found == nil { failed += 1 }
            for resource in found ?? [] {
                let key = InvoiceResourceNormalizer.key(for: resource)
                if let existing = resourcesByKey[key] {
                    if InvoiceResourceNormalizer.isNewer(resource, than: existing) {
                        resourcesByKey[key] = resource
                        changed = true
                    }
                } else {
                    resourcesByKey[key] = resource
                    order.append(key)
                    changed = true
                }
            }
            scanned += 1
            await progress(
                ScanProgress(
                    scanned: scanned,
                    total: total,
                    found: resourcesByKey.count,
                    currentSubject: subject,
                    skipped: skipped,
                    failed: failed,
                    results: changed ? InvoiceResourceNormalizer.normalize(order.compactMap { resourcesByKey[$0] }) : nil
                )
            )
        }

        do {
            try await producer.value
        } catch {
            // 一个连接出错会连带关掉其它连接，抛出来的未必是最初那个错误。
            throw cancellation.failure ?? error
        }

        return InvoiceResourceNormalizer.normalize(order.compactMap { resourcesByKey[$0] })
    }

    private static func connect(_ credentials: MailCredentials, _ cancellation: ScanCancellationToken) throws -> IMAPClient {
        try cancellation.checkCancellation()
        let client = IMAPClient()
        cancellation.attach(client)
        do {
            try client.connect()
            try cancellation.checkCancellation()
            try client.login(email: credentials.email, authCode: credentials.authCode)
            try client.selectInbox()
        } catch {
            cancellation.detach(client)
            client.close()
            throw error
        }
        return client
    }

    /// 拉一封邮件，不让它拖垮整次扫描：服务器说这封读不了就返回 nil 跳过；
    /// 连接断了就重连再试一次，还断就跳过。重连本身失败（真没网）才抛错。
    static func fetchMail<Client>(
        client: inout Client,
        reconnect: () throws -> Client,
        fetch: (Client) throws -> RawMailMessage
    ) throws -> RawMailMessage? {
        for _ in 0..<2 {
            do {
                return try fetch(client)
            } catch let error as IMAPError {
                guard case .connectionFailed = error else { return nil }
                client = try reconnect()
            }
        }
        return nil
    }
}

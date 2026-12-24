import Foundation

public final class ScanCancellationToken: @unchecked Sendable {
    private final class WeakClientBox {
        weak var client: IMAPClient?
        init(_ client: IMAPClient) { self.client = client }
    }

    private let lock = NSLock()
    private var cancelled = false
    private var storedFailure: Error?
    private var clients: [ObjectIdentifier: WeakClientBox] = [:]

    public init() {}

    public var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    /// 扫描自己出错才停下的真实原因；用户主动停止时为 nil。
    var failure: Error? {
        lock.withLock { storedFailure }
    }

    public func cancel() {
        cancel(dueTo: nil)
    }

    func cancel(dueTo error: Error?) {
        // 现在可能有多个并发调用方（UI 线程点停止 + 每个连接自己失败时也会调 cancel），
        // 只让第一个把 cancelled 从 false 改成 true 的调用者去关 socket，
        // 避免两个线程对同一个 IMAPClient 并发调用非线程安全的 close()。
        let attached: [IMAPClient] = lock.withLock {
            guard !cancelled else { return [] }
            cancelled = true
            storedFailure = error
            return clients.values.compactMap(\.client)
        }
        attached.forEach { $0.close() }
    }

    func attach(_ client: IMAPClient) {
        let shouldClose = lock.withLock {
            clients[ObjectIdentifier(client)] = WeakClientBox(client)
            return cancelled
        }
        if shouldClose {
            client.close()
        }
    }

    func detach(_ client: IMAPClient) {
        lock.withLock {
            _ = clients.removeValue(forKey: ObjectIdentifier(client))
        }
    }

    func checkCancellation() throws {
        if isCancelled || Task.isCancelled {
            throw CancellationError()
        }
    }
}

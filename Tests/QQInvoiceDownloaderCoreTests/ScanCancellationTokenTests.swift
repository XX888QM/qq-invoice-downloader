import XCTest
@testable import QQInvoiceDownloaderCore

final class ScanCancellationTokenTests: XCTestCase {
    func testIMAPIdleTimeoutInterruptsBlockedOperation() {
        let timedOut = expectation(description: "idle timeout fired")
        let finished = expectation(description: "blocked operation finished")
        let release = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            IMAPClient.performWithIdleTimeout(seconds: 0.01, onTimeout: {
                timedOut.fulfill()
                release.signal()
            }) {
                release.wait()
            }
            finished.fulfill()
        }

        wait(for: [timedOut, finished], timeout: 1)
    }

    func testIMAPIdleTimeoutIsCancelledAfterOperationFinishes() {
        let timedOut = expectation(description: "idle timeout should not fire")
        timedOut.isInverted = true

        let value = IMAPClient.performWithIdleTimeout(seconds: 0.01, onTimeout: {
            timedOut.fulfill()
        }) {
            42
        }

        XCTAssertEqual(value, 42)
        wait(for: [timedOut], timeout: 0.05)
    }

    func testCancelMakesTokenThrow() {
        let token = ScanCancellationToken()

        token.cancel()

        XCTAssertThrowsError(try token.checkCancellation()) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testCancelIsIdempotentUnderConcurrency() async {
        // 现在 cancel() 会被多个连接并发调用（用户点停止 + 每个连接失败时各自调一次），
        // 必须保证只有第一个调用真正去关 socket，否则会对同一个 IMAPClient 并发 close()。
        let token = ScanCancellationToken()
        let clients = (0..<4).map { _ in IMAPClient() }
        clients.forEach { token.attach($0) }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { token.cancel() }
            }
        }

        XCTAssertTrue(token.isCancelled)
    }
}

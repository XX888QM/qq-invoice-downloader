import XCTest
@testable import QQInvoiceDownloaderCore

final class CredentialsStoreTests: XCTestCase {
    func testSavesLoadsAndDeletesCredentials() throws {
        let store = CredentialsStore(service: "com.yunxin.qq-invoice-tests.\(UUID().uuidString)")
        defer { try? store.delete() }
        let credentials = MailCredentials(email: "test@qq.com", authCode: "secret")

        try store.save(credentials)
        XCTAssertEqual(try store.load(), credentials)

        try store.delete()
        XCTAssertNil(try store.load())
    }
}

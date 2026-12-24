import XCTest
@testable import QQInvoiceDownloaderCore

final class CredentialsLoaderTests: XCTestCase {
    func testParsesMarkdownCredentials() throws {
        let credentials = try CredentialsLoader.parse(
            """
            # QQ 邮箱 IMAP 授权码
            邮箱：boss@example.com
            IMAP 授权码：abc123xyz
            """
        )

        XCTAssertEqual(credentials.email, "boss@example.com")
        XCTAssertEqual(credentials.authCode, "abc123xyz")
    }
}

import XCTest
@testable import QQInvoiceDownloaderCore

final class InvoiceDownloaderTests: XCTestCase {
    func testRepairsLatin1MojibakeFilename() {
        // "订单1000000000000001等多个-查询字pdf格式.zip" 的 UTF-8 字节被当 Latin-1 读出来的样子。
        let mojibake = "订单1000000000000001等多个-查询字pdf格式.zip".data(using: .utf8)!
            .map { Character(UnicodeScalar($0)) }
            .reduce(into: "") { $0.append($1) }

        let repaired = InvoiceDownloader.repairLatin1Mojibake(mojibake)

        XCTAssertEqual(repaired, "订单1000000000000001等多个-查询字pdf格式.zip")
    }

    func testLeavesNormalASCIIFilenameUnchanged() {
        XCTAssertEqual(InvoiceDownloader.repairLatin1Mojibake("invoice-2026.pdf"), "invoice-2026.pdf")
    }

    func testLeavesGenuineUnicodeFilenameUnchanged() {
        // 已经是正确解码出来的中文文件名（不是乱码），Latin-1 往返应该失败或不生效，原样返回。
        XCTAssertEqual(InvoiceDownloader.repairLatin1Mojibake("订单发票.pdf"), "订单发票.pdf")
    }

    func testLeavesNilUnchanged() {
        XCTAssertNil(InvoiceDownloader.repairLatin1Mojibake(nil))
    }

    func testBuildsNuoNuoInvoiceDetailRequest() throws {
        let url = try XCTUnwrap(URL(string: "https://nnfp.jss.com.cn/scan-invoice/printQrcode?paramList=91000000000000000X!!!20000000000000000001!false&aliView=true&shortLinkSource=1&wxApplet=0"))

        let request = try XCTUnwrap(InvoiceDownloader.nuoNuoInvoiceDetailRequest(from: url))
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8)

        XCTAssertEqual(request.url?.absoluteString, "https://nnfp.jss.com.cn/scan2/getIvcDetailShow.do")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertTrue(body?.contains("paramList=91000000000000000X!!!20000000000000000001!false") == true)
        XCTAssertTrue(body?.contains("invoiceDetailMiddleUri=/scan-invoice/printQrcode") == true)
    }

    func testParsesNuoNuoPDFURLFromDetailJSON() throws {
        let raw =
            """
            {"status":"0000","data":{"invoiceSimpleVo":{"url":"https://inv.jss.com.cn/fp2/example.pdf"}}}
            """

        let url = try XCTUnwrap(InvoiceDownloader.nuoNuoPDFURL(fromDetailData: Data(raw.utf8)))

        XCTAssertEqual(url.absoluteString, "https://inv.jss.com.cn/fp2/example.pdf")
    }

    func testSavesPrefetchedInvoiceLinkWithoutRequestingNetworkAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Data("%PDF-prefetched".utf8)
        let resource = InvoiceResource(
            uid: 1,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .invoiceLink,
            name: "下载发票",
            url: URL(string: "https://invalid.invalid/one-time.pdf"),
            attachmentData: data
        )

        let file = try await InvoiceDownloader.save(resource, to: folder)

        XCTAssertEqual(file.lastPathComponent, "one-time.pdf")
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testSavesPrefetchedInvoiceLinkUsingOriginalURLFilenameInsteadOfButtonLabel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resource = InvoiceResource(
            uid: 3,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .invoiceLink,
            name: "发票PDF文件下载",
            url: URL(string: "https://eicore-invoice-26.s3.cn-north-1.jdcloud-oss.com/digital-invoice/digital_20000000000000000002.pdf?Expires=2735462113"),
            attachmentData: Data("%PDF-jd".utf8)
        )

        let file = try await InvoiceDownloader.save(resource, to: folder)

        XCTAssertEqual(file.lastPathComponent, "digital_20000000000000000002.pdf")
    }

    func testKeepsOriginalAttachmentFilenameWhenSavingPDF() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resource = InvoiceResource(
            uid: 4,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .pdfAttachment,
            name: "100000000010.pdf",
            url: nil,
            attachmentData: Data("%PDF-attach".utf8)
        )

        let file = try await InvoiceDownloader.save(resource, to: folder)

        XCTAssertEqual(file.lastPathComponent, "100000000010.pdf")
    }

    func testFallsBackToLinkNameWhenURLHasNoOriginalFilename() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resource = InvoiceResource(
            uid: 5,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .invoiceLink,
            name: "下载发票",
            url: URL(string: "https://fapiao.example.com/ekp/invoice/lqptDownload.do?qrCodeId=abc"),
            attachmentData: Data("%PDF-ums".utf8)
        )

        let file = try await InvoiceDownloader.save(resource, to: folder)

        XCTAssertEqual(file.lastPathComponent, "下载发票.pdf")
    }

    func testLinkButtonLabelDoesNotOverrideOriginalURLFilename() {
        let resource = InvoiceResource(
            uid: 6,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .invoiceLink,
            name: "电子发票.pdf",
            url: URL(string: "https://eicore-invoice-26.s3.cn-north-1.jdcloud-oss.com/digital-invoice/digital_20000000000000000002.pdf"),
            attachmentData: Data("%PDF-jd".utf8)
        )

        XCTAssertEqual(
            InvoiceDownloader.preferredDownloadFilename(resource: resource, fileExtension: "pdf"),
            "digital_20000000000000000002.pdf"
        )
        XCTAssertEqual(
            InvoiceDownloader.preferredDownloadFilename(
                resource: resource,
                suggested: "真实发票号.pdf",
                fileExtension: "pdf"
            ),
            "真实发票号.pdf"
        )
    }

    func testRejectsHTMLPayloadForInvoiceLink() {
        XCTAssertThrowsError(
            try InvoiceDownloader.validateDownloadedPayload(Data("<html>登录已失效</html>".utf8), kind: .invoiceLink)
        )
    }

    func testAcceptsPDFPayloadForInvoiceLink() {
        XCTAssertNoThrow(
            try InvoiceDownloader.validateDownloadedPayload(Data("%PDF-valid".utf8), kind: .invoiceLink)
        )
    }

    func testSavesPrefetchedOFDInvoiceLinkWithOFDFileExtension() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Data([0x50, 0x4B, 0x03, 0x04, 0x0A, 0x00])
        let resource = InvoiceResource(
            uid: 2,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .invoiceLink,
            name: "OFD发票下载",
            url: URL(string: "https://invoice.example.com/invoice.ofd"),
            attachmentData: data
        )

        let file = try await InvoiceDownloader.save(resource, to: folder)

        XCTAssertEqual(file.lastPathComponent, "invoice.ofd")
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testDirectFileURLPrefersPDFAndResolvesRelativeLink() {
        let html = """
        <a href="files/invoice.zip">压缩包</a>
        <a href="/fp/260706.pdf?token=1">下载发票</a>
        """
        let base = URL(string: "https://fp.example.com/view/detail")!

        let url = InvoiceDownloader.directFileURL(inHTML: html, baseURL: base)

        XCTAssertEqual(url?.absoluteString, "https://fp.example.com/fp/260706.pdf?token=1")
    }

    func testDirectFileURLIgnoresPageWithoutAFileLink() {
        let html = """
        <a href="https://fp.example.com/">发票首页</a>
        <a href="https://fp.example.com/invoice/detail">查看发票</a>
        """
        let base = URL(string: "https://fp.example.com/invoice/detail")!

        XCTAssertNil(InvoiceDownloader.directFileURL(inHTML: html, baseURL: base))
    }

    func testResolvedWebEntryKeepsPDFFromTheFirstResponse() async throws {
        let page = URL(string: "https://fp.example.com/view")!
        let pdf = Data("%PDF-direct".utf8)
        var calls = 0

        let resolved = try await InvoiceDownloader.resolvedWebEntry(from: page) { url in
            calls += 1
            return InvoiceDownloader.RemoteFetch(data: pdf, url: url, suggestedFilename: nil)
        }

        XCTAssertEqual(calls, 1)
        XCTAssertEqual(resolved.data, pdf)
    }

    func testResolvedWebEntryFollowsOneHTMLHopToPDF() async throws {
        let page = URL(string: "https://fp.example.com/view")!
        let fileURL = URL(string: "https://fp.example.com/fp/260706.pdf")!
        let html = Data(#"<a href="/fp/260706.pdf">下载发票</a>"#.utf8)
        let pdf = Data("%PDF-hop".utf8)
        var calls: [URL] = []

        let resolved = try await InvoiceDownloader.resolvedWebEntry(from: page) { url in
            calls.append(url)
            if calls.count == 1 {
                return InvoiceDownloader.RemoteFetch(data: html, url: page, suggestedFilename: nil)
            }
            return InvoiceDownloader.RemoteFetch(data: pdf, url: fileURL, suggestedFilename: "260706.pdf")
        }

        XCTAssertEqual(calls, [page, fileURL])
        XCTAssertEqual(resolved.data, pdf)
        XCTAssertEqual(resolved.url, fileURL)
    }

    func testResolvedWebEntryStopsWhenTheSecondHopIsStillHTML() async {
        let page = URL(string: "https://fp.example.com/view")!
        let html = Data(#"<a href="https://fp.example.com/file.pdf">下载</a>"#.utf8)
        let login = Data("<html>请登录后再下载</html>".utf8)
        var calls = 0

        do {
            _ = try await InvoiceDownloader.resolvedWebEntry(from: page) { url in
                calls += 1
                if calls == 1 {
                    return InvoiceDownloader.RemoteFetch(data: html, url: page, suggestedFilename: nil)
                }
                return InvoiceDownloader.RemoteFetch(data: login, url: url, suggestedFilename: nil)
            }
            XCTFail("应该停在第二跳")
        } catch let error as DownloadError {
            XCTAssertEqual(error, .webEntryNeedsBrowser)
            XCTAssertEqual(calls, 2)
        } catch {
            XCTFail("意外错误 \(error)")
        }
    }

    func testSavesPDFFoundFromWebEntryPage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = URL(string: "https://fp.example.com/view")!
        let pdf = Data("%PDF-saved-from-page".utf8)
        let resource = InvoiceResource(
            uid: 8,
            subject: "电子发票",
            from: "",
            date: "",
            kind: .webEntry,
            name: "查看发票",
            url: page,
            attachmentData: nil
        )

        let file = try await InvoiceDownloader.save(resource, to: folder, fetch: { url in
            if url == page {
                let html = Data(#"<html><a href="/inv/2607061925.pdf">下载发票</a></html>"#.utf8)
                return InvoiceDownloader.RemoteFetch(data: html, url: page, suggestedFilename: nil)
            }
            return InvoiceDownloader.RemoteFetch(
                data: pdf,
                url: URL(string: "https://fp.example.com/inv/2607061925.pdf")!,
                suggestedFilename: nil
            )
        })

        XCTAssertEqual(file.lastPathComponent, "2607061925.pdf")
        XCTAssertEqual(try Data(contentsOf: file), pdf)
    }

    func testWeChatShortLinkOpensMiniProgram() throws {
        let url = try XCTUnwrap(URL(string: "https://wxmpurl.cn/testTicket01"))

        let wechat = try XCTUnwrap(InvoiceDownloader.weChatMiniProgramURL(for: url))

        XCTAssertEqual(wechat.absoluteString, "weixin://dl/business/?t=testTicket01")
    }

    func testOrdinaryInvoiceLinkIsNotAWeChatMiniProgram() throws {
        let url = try XCTUnwrap(URL(string: "https://fp.example.com/inv/2607061925.pdf"))

        XCTAssertNil(InvoiceDownloader.weChatMiniProgramURL(for: url))
    }
}

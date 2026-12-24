import XCTest
@testable import QQInvoiceDownloaderCore

/// 漏票 / 重复算钱 / 乱码 / 扫描中断这几类真实踩过的坑的回归测试。
final class InvoiceAccuracyTests: XCTestCase {
    // MARK: 文件名和标题

    func testAdjacentEncodedWordsJoinWithoutSpaces() {
        let value = "\(encodedWord("示例市"))\r\n \(encodedWord("某某科技.p")) \(encodedWord("df"))"
        XCTAssertEqual(MIMEParser.decodeHeader(value), "示例市某某科技.pdf")
    }

    func testEncodedWordsSplitInsideOneCharacterStillDecode() {
        let bytes = Data("发票".utf8)
        let words = [bytes.prefix(4), bytes.dropFirst(4)]
            .map { "=?UTF-8?B?\(Data($0).base64EncodedString())?=" }
        XCTAssertEqual(MIMEParser.decodeHeader(words.joined(separator: " ")), "发票")
    }

    func testSpacesNextToPlainTextSurviveHeaderDecoding() {
        XCTAssertEqual(
            MIMEParser.decodeHeader("Re: \(encodedWord("发票")) from Apple Inc"),
            "Re: 发票 from Apple Inc"
        )
    }

    func testSegmentedAttachmentFilenamesAreJoined() {
        let mail = parse(parts: [
            attachmentPart("filename*0*=utf-8''%E5%8F%91; filename*1*=%E7%A5%A8-; filename*2=\"01.pdf\"", Data("%PDF-a".utf8)),
            attachmentPart("filename*=GB18030''%B7%A2%C6%B1.pdf", Data("%PDF-b".utf8))
        ])
        XCTAssertEqual(mail.attachments.map(\.filename), ["发票-01.pdf", "发票.pdf"])
    }

    func testUnnamedAttachmentIsOnlyTreatedAsPDFWhenItReallyIsOne() {
        let mail = parse(parts: [
            attachmentPart("", Data("%PDF-real".utf8)),
            attachmentPart("", Data("<xml/>".utf8))
        ])
        XCTAssertEqual(mail.attachments.map { $0.filename.hasSuffix(".pdf") }, [true, false])
        XCTAssertEqual(InvoiceClassifier.resources(from: mail).count, 1)
    }

    func testOneInvoiceSentAsPDFOFDAndXMLIsCountedOnce() {
        let mail = parse(
            body: "价税合计 ¥11.85 <a href=\"https://ims.example.com/d?id=1\">点击下载PDF</a>",
            parts: ["pdf", "ofd", "xml"].map {
                attachmentPart("filename*0*=utf-8''%E5%8F%91; filename*1*=%E7%A5%A8.\($0)", Data("%PDF-\($0)".utf8))
            }
        )
        let rows = normalized(mail)
        XCTAssertEqual(rows.map(\.amount), ["11.85"])
    }

    func testMailAmountIsNotCopiedOntoEveryPDFAttachment() {
        let rows = normalized(mail(
            body: "价税合计 ¥50.00",
            attachments: ["发票.pdf", "行程单.pdf"].map {
                MailAttachment(filename: $0, mimeType: "application/pdf", data: Data("%PDF-\($0)".utf8))
            }
        ))
        XCTAssertEqual(rows.map(\.amount), [nil, nil])
    }

    func testMailAmountIsCountedOnceHoweverTheInvoiceIsOffered() {
        let pdf = MailAttachment(filename: "a.pdf", mimeType: "application/pdf", data: Data("%PDF-a".utf8))
        let zip = link("https://x.com/a.zip", "全部下载")
        let web = link("https://x.com/d", "查看发票")
        let cases: [(attachments: [MailAttachment], links: [MailLink], owner: InvoiceResourceKind)] = [
            ([pdf], [zip], .pdfAttachment),
            ([pdf], [zip, web], .pdfAttachment),
            ([], [zip, web], .archiveLink),
            ([], [web, link("https://x.com/e", "发票中心")], .webEntry)
        ]
        for item in cases {
            let rows = normalized(mail(body: "价税合计 ¥100.00", attachments: item.attachments, links: item.links))
            XCTAssertEqual(rows.count, item.attachments.count + item.links.count)
            XCTAssertEqual(rows.compactMap(\.amount), ["100.00"])
            XCTAssertEqual(rows.first { $0.amount != nil }?.kind, item.owner)
        }
    }

    func testMailAmountIsNotGuessedBetweenSeveralArchivesOrPDFs() {
        let zips = normalized(mail(body: "价税合计 ¥100.00", links: [
            link("https://x.com/a.zip", "下载1"), link("https://x.com/b.zip", "下载2")
        ]))
        XCTAssertEqual(zips.map(\.amount), [nil, nil])

        let pdfsAndLink = normalized(mail(
            body: "价税合计 ¥100.00",
            attachments: ["a", "b"].map { MailAttachment(filename: "\($0).pdf", mimeType: "application/pdf", data: Data("%PDF-\($0)".utf8)) },
            links: [link("https://x.com/a.pdf", "下载PDF")]
        ))
        XCTAssertEqual(pdfsAndLink.map(\.amount), [nil, nil, nil])
    }

    func testHelpLinksDoNotPushAsideTheRealInvoice() {
        for label in ["如何查看PDF发票", "PDF发票使用说明", "下载PDF发票阅读器"] {
            let help = link("https://x.com/help", label)
            let nuonuo = normalized(mail(body: "价税合计 ¥100.00", links: [help, link("https://nnfp.jss.com.cn/a", "查看发票")]))
            XCTAssertEqual(nuonuo.map(\.name), ["查看发票"], label)
            XCTAssertEqual(nuonuo.map(\.amount), ["100.00"], label)

            let ofd = normalized(mail(attachments: [
                MailAttachment(filename: "a.ofd", mimeType: "application/octet-stream", data: Data([0x50, 0x4B, 3, 4]))
            ], links: [help]))
            XCTAssertEqual(ofd.map(\.name), ["a.ofd"], label)
        }
    }

    func testRealPDFFileIsKeptEvenIfItsLabelSoundsLikeHelp() {
        let rows = normalized(mail(links: [link("https://x.com/fp.pdf", "发票说明")]))
        XCTAssertEqual(rows.map(\.kind), [.invoiceLink])
    }

    // MARK: 老编码

    func testDecodesRawGBKBody() {
        let mail = MIMEParser.parse(uid: 1, data: plainMail(charset: "gb18030", encoding: "8bit", body: gb18030("您的电子发票已开具")))
        XCTAssertTrue(mail.bodyText.contains("您的电子发票已开具"), mail.bodyText)
    }

    func testDecodesRawGBKHeaders() {
        var data = Data("Subject: ".utf8)
        data.append(gb18030("电子发票"))
        data.append(Data("\r\nContent-Type: text/plain\r\n\r\nhi".utf8))
        XCTAssertEqual(MIMEParser.parse(uid: 1, data: data).subject, "电子发票")
    }

    func testGB2312LabelAlsoDecodesRareCharacters() {
        for name in ["陶喆", "朱镕", "王玥"] {
            let mail = MIMEParser.parse(uid: 1, data: plainMail(charset: "gb2312", encoding: "base64", body: gb18030(name).base64EncodedData()))
            XCTAssertTrue(mail.bodyText.contains(name), mail.bodyText)
        }
    }

    func testRawUTF8TextEndingInNewlineLikeByteSurvives() {
        // "充" 的 UTF-8 末字节是 0x85，按 Latin-1 看是换行符，裁边时不能被吃掉。
        let mail = parse(body: "充", parts: [])
        XCTAssertTrue(mail.bodyText.contains("充"), mail.bodyText)
        XCTAssertEqual(MIMEParser.parse(uid: 1, data: Data("Subject: 充\r\n\r\nhi".utf8)).subject, "充")
    }

    // MARK: 一封邮件多张票

    func testEachInvoiceLinkInOneMailStaysSelectable() {
        for links in [
            [link("https://nnfp.jss.com.cn/aaa", "查看发票"), link("https://nnfp.jss.com.cn/bbb", "查看发票")],
            [link("https://x.com/1.pdf", "发票1"), link("https://x.com/2.pdf", "发票2")],
            [link("https://x.com/1.pdf", "餐饮发票"), link("https://x.com/2.pdf", "住宿发票")]
        ] {
            let rows = normalized(mail(body: "价税合计 ¥100.00", links: links))
            XCTAssertEqual(Set(rows.compactMap(\.url)), Set(links.map(\.url)))
            // 邮件里的总额不知道属于哪张，宁可留空等下载后识别，也不能每张都算一遍。
            XCTAssertEqual(rows.map(\.amount), [nil, nil])
        }
    }

    func testFormatsOfEachInvoicePairUpInMailOrder() {
        let rows = normalized(mail(links: [
            link("https://x.com/1.pdf", "PDF"), link("https://x.com/1.ofd", "OFD"),
            link("https://x.com/2.pdf", "PDF"), link("https://x.com/2.ofd", "OFD")
        ]))
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertEqual(
                row.alternates.map { $0.url?.deletingPathExtension() },
                [row.url?.deletingPathExtension()]
            )
        }
    }

    func testSeparatedInvoicesStaySeparatedAfterCacheRestore() {
        let rows = normalized(mail(links: [
            link("https://x.com/1.pdf", "PDF"), link("https://x.com/1.ofd", "OFD"),
            link("https://x.com/2.pdf", "PDF"), link("https://x.com/2.ofd", "OFD")
        ]))
        let again = InvoiceResourceNormalizer.normalize(rows)
        XCTAssertEqual(again.map(\.url), rows.map(\.url))
        XCTAssertEqual(again.map { $0.alternates.map(\.url) }, rows.map { $0.alternates.map(\.url) })
    }

    func testDifferentButtonsForOneInvoiceStillFold() {
        let rows = normalized(mail(body: "价税合计 ¥100.00", links: [
            link("https://nnfp.jss.com.cn/aaa", "查看发票"),
            link("https://x.com/download?f=1", "下载PDF发票")
        ]))
        XCTAssertEqual(rows.map(\.amount), ["100.00"])
        XCTAssertEqual(rows.first?.alternates.count, 1)
    }

    // MARK: ZIP / OFD / http

    func testKeepsZIPAndOFDAttachmentsWhenThereIsNoPDF() {
        for name in ["发票.zip", "发票.ofd"] {
            let rows = normalized(mail(body: "价税合计 ¥9.00", attachments: [
                MailAttachment(filename: name, mimeType: "application/octet-stream", data: Data([0x50, 0x4B, 3, 4]))
            ]))
            XCTAssertEqual(rows.map(\.name), [name])
            XCTAssertEqual(rows.map(\.amount), ["9.00"])
        }
    }

    func testSavesZIPAttachmentUnderItsOwnName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let row = try XCTUnwrap(normalized(mail(attachments: [
            MailAttachment(filename: "报销.zip", mimeType: "application/zip", data: Data([0x50, 0x4B, 3, 4]))
        ])).first)
        let file = try await InvoiceDownloader.save(row, to: folder)
        XCTAssertEqual(file.lastPathComponent, "报销.zip")
    }

    func testEmptyAttachmentIsNotSavedAsSuccess() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broken = InvoiceResource(uid: 1, subject: "", from: "", date: "", kind: .pdfAttachment, name: "a.pdf", url: nil, attachmentData: Data())
        do {
            _ = try await InvoiceDownloader.save(broken, to: folder)
            XCTFail("空附件不能算下载成功")
        } catch {}
    }

    func testZIPLinkMentioningPDFIsAnArchive() {
        let rows = normalized(mail(links: [link("https://x.com/a.zip", "下载PDF压缩包")]))
        XCTAssertEqual(rows.map(\.kind), [.archiveLink])
    }

    func testPlainHTTPLinksAreUpgradedToHTTPS() {
        for (old, new) in [
            ("http://x.com/a.pdf?b=1", "https://x.com/a.pdf?b=1"),
            ("http://x.com:80/a.pdf", "https://x.com/a.pdf"),
            ("https://x.com/a.pdf", "https://x.com/a.pdf")
        ] {
            XCTAssertEqual(InvoiceDownloader.secureURL(URL(string: old)!).absoluteString, new)
        }
    }

    // MARK: 误认和红字

    func testShortEnglishKeywordsNeedWordBoundaries() {
        for text in ["your private reservation", "please activate", "goofd"] {
            XCTAssertFalse(InvoiceClassifier.isInvoiceMail(mail(subject: "hi", body: text)), text)
        }
        for text in ["VAT receipt", "含vat税", "文件 1.ofd", "einvoice"] {
            XCTAssertTrue(InvoiceClassifier.isInvoiceMail(mail(subject: "hi", body: text)), text)
        }
    }

    func testRedInvoiceAmountsStayNegative() {
        for text in ["¥-128.00", "-¥128.00", "价税合计（小写）¥-128.00", "价税合计（小写）-128.00", "价税合计 -¥128.00", "<TotalAmount>-128.00</TotalAmount>"] {
            XCTAssertEqual(amount(text), "-128.00", text)
        }
    }

    func testDashUsedAsSeparatorIsNotAMinusSign() {
        for text in ["电子发票-¥128.00", "发票金额 - ¥128.00", "合计金额-128.00"] {
            XCTAssertEqual(amount(text), "128.00", text)
        }
    }

    // MARK: 扫描不因一封邮件中断

    func testUnreadableMailIsSkippedWithoutReconnecting() throws {
        var reconnects = 0
        var client = 0
        let mail = try InvoiceScanService.fetchMail(client: &client, reconnect: { reconnects += 1; return 1 }) { _ in
            throw IMAPError.badResponse("没有正文")
        }
        XCTAssertNil(mail)
        XCTAssertEqual(reconnects, 0)
    }

    func testDroppedConnectionReconnectsAndRetriesTheSameMail() throws {
        var client = 0
        let mail = try InvoiceScanService.fetchMail(client: &client, reconnect: { 1 }) { current in
            if current == 0 { throw IMAPError.connectionFailed("断了") }
            return RawMailMessage(uid: 7, data: Data(), receivedAt: nil)
        }
        XCTAssertEqual(mail?.uid, 7)
        XCTAssertEqual(client, 1)
    }

    func testMailThatKeepsDroppingTheConnectionIsSkippedOnAFreshConnection() throws {
        var client = 0
        let mail = try InvoiceScanService.fetchMail(client: &client, reconnect: { 2 }) { _ in
            throw IMAPError.connectionFailed("断了")
        }
        XCTAssertNil(mail)
        XCTAssertEqual(client, 2)
    }

    func testNetworkOutageStopsTheScanWithTheRealError() {
        var client = 0
        XCTAssertThrowsError(try InvoiceScanService.fetchMail(
            client: &client,
            reconnect: { throw IMAPError.connectionFailed("没网") },
            fetch: { _ in throw IMAPError.connectionFailed("断了") }
        )) { XCTAssertEqual($0 as? IMAPError, .connectionFailed("没网")) }
    }

    func testTokenRemembersFailureButNotAfterUserCancel() {
        let failed = ScanCancellationToken()
        failed.cancel(dueTo: IMAPError.connectionFailed("没网"))
        failed.cancel(dueTo: IMAPError.connectionFailed("后到的"))
        XCTAssertEqual(failed.failure as? IMAPError, .connectionFailed("没网"))

        let stopped = ScanCancellationToken()
        stopped.cancel()
        stopped.cancel(dueTo: IMAPError.connectionFailed("被停止连带的"))
        XCTAssertNil(stopped.failure)
    }

    // MARK: helpers

    private func encodedWord(_ text: String) -> String {
        "=?utf-8?B?\(Data(text.utf8).base64EncodedString())?="
    }

    private func gb18030(_ text: String) -> Data {
        let encoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return text.data(using: String.Encoding(rawValue: encoding))!
    }

    private func plainMail(charset: String, encoding: String, body: Data) -> Data {
        Data("Subject: t\r\nContent-Type: text/plain; charset=\(charset)\r\nContent-Transfer-Encoding: \(encoding)\r\n\r\n".utf8) + body
    }

    private func attachmentPart(_ parameters: String, _ data: Data) -> String {
        "Content-Type: application/octet-stream\r\nContent-Disposition: attachment; \(parameters)\r\nContent-Transfer-Encoding: base64\r\n\r\n\(data.base64EncodedString())"
    }

    private func parse(body: String = "发票", parts: [String]) -> ParsedMail {
        let all = ["Content-Type: text/html; charset=utf-8\r\n\r\n\(body)"] + parts
        let raw = "Subject: \(encodedWord("发票交付"))\r\nContent-Type: multipart/mixed; boundary=B\r\n\r\n"
            + all.map { "--B\r\n\($0)\r\n" }.joined() + "--B--\r\n"
        return MIMEParser.parse(uid: 1, data: Data(raw.utf8))
    }

    private func mail(subject: String = "电子发票", body: String = "", attachments: [MailAttachment] = [], links: [MailLink] = []) -> ParsedMail {
        ParsedMail(uid: 1, subject: subject, from: "a@b.com", date: "", bodyText: body, attachments: attachments, links: links)
    }

    private func link(_ url: String, _ label: String) -> MailLink {
        MailLink(url: URL(string: url)!, label: label)
    }

    private func normalized(_ mail: ParsedMail) -> [InvoiceResource] {
        InvoiceResourceNormalizer.normalize(InvoiceClassifier.resources(from: mail))
    }

    private func amount(_ text: String) -> String? {
        InvoiceClassifier.amount(from: MailAttachment(filename: "a.xml", mimeType: "text/xml", data: Data(text.utf8)))
    }
}

import AppKit
import Foundation
import XCTest
@testable import QQInvoiceDownloaderCore

final class MIMEParserTests: XCTestCase {
    func testWeChatPDFButtonBecomesManualEntryWithoutLosingAmount() {
        let mail = MIMEParser.parse(uid: 90, data: Data("""
        Subject: 示例发票
        From: 示例发票服务平台 <invoice@example.com>
        Content-Type: text/html; charset=UTF-8

        发票金额：1698.44
        <a href="https://wxmpurl.cn/test-invoice">点击下载 PDF 文件</a>
        """.utf8))
        let results = InvoiceClassifier.resources(from: mail)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.kind, .webEntry)
        XCTAssertEqual(results.first?.requiresWeChat, true)
        XCTAssertEqual(results.first?.amount, "1698.44")
    }

    func testWeChatRuleDoesNotReplaceRealAttachmentsOrOtherHosts() {
        for (kind, address) in [
            (InvoiceResourceKind.pdfAttachment, "https://wxmpurl.cn/test"),
            (.invoiceLink, "https://example.com/file.pdf"),
            (.invoiceLink, "https://wxmpurl.cn.example.com/file.pdf"),
            (.invoiceLink, "https://example.com/file.pdf?redirect=wxmpurl.cn")
        ] {
            let resource = InvoiceResource(
                uid: 90, subject: "发票", from: "", date: "", kind: kind,
                name: "发票.pdf", url: URL(string: address), attachmentData: nil
            )
            XCTAssertEqual(resource.kind, kind)
            XCTAssertFalse(resource.requiresWeChat)
        }
    }

    func testDirectOFDStaysPrimaryWhenWeChatButtonSaysPDF() {
        let mail = ParsedMail(
            uid: 90, subject: "发票", from: "", date: "", bodyText: "",
            attachments: [], links: [
                MailLink(url: URL(string: "https://wxmpurl.cn/test")!, label: "点击下载 PDF 文件"),
                MailLink(url: URL(string: "https://example.com/invoice.ofd")!, label: "OFD")
            ]
        )
        let results = InvoiceResourceNormalizer.normalize(InvoiceClassifier.resources(from: mail))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.kind, .invoiceLink)
        XCTAssertEqual(results.first?.alternates.first?.requiresWeChat, true)
    }

    func testExtractsPDFAttachmentAndInvoiceLink() {
        let pdfData = Data("%PDF-test".utf8).base64EncodedString()
        let raw =
            """
            Subject: =?UTF-8?B?55S15a2Q5Y+R56Wo?=
            From: invoice@example.com
            Date: Tue, 07 Jul 2026 10:00:00 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/html; charset=UTF-8
            Content-Transfer-Encoding: quoted-printable

            <a href=3D"https://example.com/download/invoice.pdf">下载发票</a>
            --b1
            Content-Type: application/pdf; name="invoice.pdf"
            Content-Disposition: attachment; filename="invoice.pdf"
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 1, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(mail.subject, "电子发票")
        XCTAssertEqual(mail.attachments.first?.data, Data("%PDF-test".utf8))
        XCTAssertTrue(resources.contains { $0.kind == .pdfAttachment })
        XCTAssertTrue(resources.contains { $0.kind == .invoiceLink })
    }

    func testKeepsOnlyPDFFromPDFXMLOFDAttachments() {
        let pdfData = Data("%PDF-test".utf8).base64EncodedString()
        let xmlData = Data("<xml />".utf8).base64EncodedString()
        let ofdData = Data("ofd".utf8).base64EncodedString()
        let raw =
            """
            Subject: 神州租车电子发票
            From: web_zuche09@zuche.com
            Date: Tue, 07 Jul 2026 10:00:00 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/plain; charset=UTF-8

            税务查询 https://inv-veri.chinatax.gov.cn/xgxz.html
            --b1
            Content-Type: application/pdf; name="100000000009.pdf"
            Content-Disposition: attachment; filename="100000000009.pdf"
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1
            Content-Type: application/xml; name="100000000009.xml"
            Content-Disposition: attachment; filename="100000000009.xml"
            Content-Transfer-Encoding: base64

            \(xmlData)
            --b1
            Content-Type: application/ofd; name="100000000009.ofd"
            Content-Disposition: attachment; filename="100000000009.ofd"
            Content-Transfer-Encoding: base64

            \(ofdData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 10, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .pdfAttachment)
        XCTAssertEqual(resources.first?.name, "100000000009.pdf")
    }

    func testExtractsInvoiceAmountFromMailBody() {
        let pdfData = Data("%PDF-test".utf8).base64EncodedString()
        let raw =
            """
            Subject: 【电子发票】示例市示例区示例餐饮有限责任公司
            From: it_fapiao@meituan.com
            Date: Tue, 07 Jul 2026 18:01:17 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/plain; charset=UTF-8

            发票金额：388.00元
            --b1
            Content-Type: application/pdf; name="invoice.pdf"
            Content-Disposition: attachment; filename="invoice.pdf"
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 21, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.first?.amount, "388.00")
    }

    func testDoesNotTreatBareCurrencyInMailBodyAsInvoiceTotal() {
        let raw =
            """
            Subject: 电子发票下载
            From: invoice@example.com
            Date: Tue, 07 Jul 2026 18:01:17 +0800
            Content-Type: text/html; charset=UTF-8

            优惠金额 ¥10.00，实际金额请以发票为准。
            <a href="https://example.com/invoice.zip">下载发票</a>
            """

        let mail = MIMEParser.parse(uid: 26, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertNil(resources.first?.amount)
    }

    func testExtractsInvoiceAmountFromXMLAttachment() {
        let pdfData = Data("%PDF-test".utf8).base64EncodedString()
        let xmlData = Data("<Invoice><TaxInclusiveTotalAmount>1305.69</TaxInclusiveTotalAmount></Invoice>".utf8).base64EncodedString()
        let raw =
            """
            Subject: 电子发票
            From: invoice@example.com
            Date: Tue, 07 Jul 2026 18:01:17 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: application/pdf; name="invoice.pdf"
            Content-Disposition: attachment; filename="invoice.pdf"
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1
            Content-Type: application/xml; name="invoice.xml"
            Content-Disposition: attachment; filename="invoice.xml"
            Content-Transfer-Encoding: base64

            \(xmlData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 22, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.first?.amount, "1305.69")
    }

    func testExtractsInvoiceAmountFromPDFAttachmentText() {
        let pdfData = makePDFData(text: "电子发票\n价税合计（大写） 肆拾陆圆肆角捌分 ¥46.48\n（小写）").base64EncodedString()
        let raw =
            """
            Subject: 电子发票
            From: invoice@example.com
            Date: Tue, 07 Jul 2026 18:01:17 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: application/pdf; name="invoice.pdf"
            Content-Disposition: attachment; filename="invoice.pdf"
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 23, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.first?.amount, "46.48")
    }

    func testRecognizesInvoiceFromPDFContentWhenMailHasNoKeywords() {
        let pdfData = makePDFData(text: "电子发票\n价税合计 ¥88.00").base64EncodedString()
        let raw =
            """
            Subject: 附件请查收
            From: service@example.com
            Date: Tue, 07 Jul 2026 18:01:17 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/plain; charset=UTF-8

            请查收附件。
            --b1
            Content-Type: application/pdf; name="123456.pdf"
            Content-Disposition: attachment; filename="123456.pdf"
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 24, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.amount, "88.00")
    }

    func testAssignsEachPDFAttachmentItsOwnAmount() {
        let firstPDF = makePDFData(text: "电子发票\n价税合计 ¥31.00").base64EncodedString()
        let secondPDF = makePDFData(text: "电子发票\n价税合计 ¥44.00").base64EncodedString()
        let raw =
            """
            Subject: 电子发票附件
            From: invoice@example.com
            Date: Tue, 07 Jul 2026 18:01:17 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: application/pdf; name="first.pdf"
            Content-Disposition: attachment; filename="first.pdf"
            Content-Transfer-Encoding: base64

            \(firstPDF)
            --b1
            Content-Type: application/pdf; name="second.pdf"
            Content-Disposition: attachment; filename="second.pdf"
            Content-Transfer-Encoding: base64

            \(secondPDF)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 25, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.map(\.amount), ["31.00", "44.00"])
    }

    func testDoesNotGroupDistinctPDFAttachmentsFromSameEmail() {
        let resources = InvoiceResourceNormalizer.normalize([
            InvoiceResource(uid: 26, subject: "电子发票", from: "", date: "", kind: .pdfAttachment, name: "first.pdf", url: nil, attachmentData: Data("%PDF-first".utf8)),
            InvoiceResource(uid: 26, subject: "电子发票", from: "", date: "", kind: .pdfAttachment, name: "second.pdf", url: nil, attachmentData: Data("%PDF-second".utf8))
        ])

        XCTAssertEqual(resources.count, 2)
        XCTAssertTrue(resources.allSatisfy { $0.alternates.isEmpty })
    }

    func testGroupsSinglePDFAttachmentWithItsDownloadLink() {
        let resources = InvoiceResourceNormalizer.normalize([
            InvoiceResource(uid: 27, subject: "电子发票", from: "", date: "", kind: .pdfAttachment, name: "invoice.pdf", amount: "88.00", url: nil, attachmentData: Data("%PDF-only".utf8)),
            InvoiceResource(uid: 27, subject: "电子发票", from: "", date: "", kind: .invoiceLink, name: "发票PDF下载", amount: "88.00", url: URL(string: "https://example.com/invoice.pdf"), attachmentData: nil)
        ])

        // 同一张票的两种拿法必须合成一行，否则列表重复、选中合计把这张票算两遍。
        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .pdfAttachment)
        XCTAssertEqual(resources.first?.alternates.map(\.name), ["发票PDF下载"])
    }

    func testGroupsPDFAttachmentWithInvoiceLinkAndWebEntry() {
        let resources = InvoiceResourceNormalizer.normalize([
            InvoiceResource(uid: 29, subject: "电子发票", from: "", date: "", kind: .pdfAttachment, name: "invoice.pdf", amount: "100.00", url: nil, attachmentData: Data("%PDF-full".utf8)),
            InvoiceResource(uid: 29, subject: "电子发票", from: "", date: "", kind: .invoiceLink, name: "点击查看发票", amount: "100.00", url: URL(string: "https://example.com/invoice.pdf"), attachmentData: nil),
            InvoiceResource(uid: 29, subject: "电子发票", from: "", date: "", kind: .webEntry, name: "点击查看OFD发票", amount: "100.00", url: URL(string: "https://example.com/view.ofd"), attachmentData: nil)
        ])

        // 同一封邮件里的 1 个 PDF 附件 + 网页链接/OFD 入口必须聚合成单张发票，不重复算金额与项数
        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .pdfAttachment)
        XCTAssertEqual(resources.first?.amount, "100.00")
        XCTAssertEqual(resources.first?.alternates.count, 2)
    }

    func testDoesNotGroupPDFAttachmentWithArchiveOrWebEntryLink() {
        let resources = InvoiceResourceNormalizer.normalize([
            InvoiceResource(uid: 28, subject: "电子发票", from: "", date: "", kind: .pdfAttachment, name: "invoice.pdf", url: nil, attachmentData: Data("%PDF-one".utf8)),
            InvoiceResource(uid: 28, subject: "电子发票", from: "", date: "", kind: .archiveLink, name: "发票包.zip", url: URL(string: "https://example.com/all.zip"), attachmentData: nil),
            InvoiceResource(uid: 28, subject: "电子发票", from: "", date: "", kind: .webEntry, name: "查看发票", url: URL(string: "https://example.com/detail"), attachmentData: nil)
        ])

        // 压缩包和网页入口里可能装着别的票，不能当成同一张票的其它格式藏起来。
        XCTAssertEqual(resources.count, 3)
        XCTAssertTrue(resources.allSatisfy { $0.alternates.isEmpty })
    }

    func testExtractsMerchantNameFromSenderHeader() {
        XCTAssertEqual(MailSender.displayName(from: "滴滴出行 <no-reply@didiglobal.com>"), "滴滴出行")
        XCTAssertEqual(MailSender.displayName(from: "\"携程商旅\" <fp@ctrip.com>"), "携程商旅")
        XCTAssertEqual(MailSender.displayName(from: "<billing@aliyun.com>"), "billing")
        XCTAssertEqual(MailSender.displayName(from: "billing@aliyun.com"), "billing")
        XCTAssertEqual(MailSender.displayName(from: "   "), "未知发件人")
    }

    func testDetectsIMAPAuthenticationFailure() {
        XCTAssertTrue(
            IMAPError.commandFailed("A0002 NO Login fail. Please enter your authorization code to login.")
                .isAuthenticationFailure
        )
        XCTAssertFalse(IMAPError.commandFailed("A0003 NO SELECT failed").isAuthenticationFailure)
        XCTAssertFalse(IMAPError.connectionFailed("网络断开").isAuthenticationFailure)
    }

    func testKeepsJDPDFLinkAndSkipsXMLLink() {
        let raw =
            """
            Subject: 您的京东订单电子发票已开具
            From: customer_service@jd.com
            Date: Tue, 07 Jul 2026 19:15:00 +0800
            Content-Type: text/html; charset=UTF-8

            发票号码 2000000000000000003
            <a href="https://invoice.jd.example/download?type=xml">发票XML文件下载</a>
            <a href="https://invoice.jd.example/download?type=pdf">发票PDF文件下载</a>
            """

        let mail = MIMEParser.parse(uid: 11, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .invoiceLink)
        XCTAssertEqual(resources.first?.name, "发票PDF文件下载")
        XCTAssertEqual(resources.first?.url?.absoluteString, "https://invoice.jd.example/download?type=pdf")
    }

    func testSkipsGenericInvoiceWebEntryLink() {
        let raw =
            """
            Subject: 神州租车电子发票
            From: web_zuche13@zuche.com
            Date: Mon, 06 Jul 2026 19:51:47 +0800
            Content-Type: text/html; charset=UTF-8

            您提交的订单电子发票已开票。
            <a href="https://m.zuche.com/index.do#/business/entry?from=invoice">index.do</a>
            """

        let mail = MIMEParser.parse(uid: 12, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertTrue(resources.isEmpty)
    }

    func testSkipsCtripPermissionBlockedWebEntry() {
        let raw =
            """
            Subject: 携程: 电子报销凭证
            From: no-reply@ctrip.com
            Date: Wed, 08 Jul 2026 13:35:00 +0800
            Content-Type: text/html; charset=UTF-8

            <a href="https://flights.ctrip.com/webapp/nfesdelivery/delivery/detail.html?orderId=123">报销凭证详情</a>
            """

        let mail = MIMEParser.parse(uid: 13, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertTrue(resources.isEmpty)
    }

    func testKeepsCtripReimbursementArchiveLink() {
        let raw =
            """
            Subject: 携程: 电子报销凭证
            From: Ctrip <ENGLISH_FLIGHT_SUPPORT@CTRIP.COM>
            Date: Wed, 08 Jul 2026 13:35:00 +0800
            Content-Type: text/html; charset=UTF-8

            <a href="https://file.c-ctrip.com/file/temp/66288900.zip">点击立即获取！</a>
            <a href="https://flights.ctrip.com/webapp/nfesdelivery/delivery/detail.html?orderId=123">报销凭证详情</a>
            """

        let mail = MIMEParser.parse(uid: 15, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .archiveLink)
        XCTAssertEqual(resources.first?.name, "66288900.zip")
    }

    func testKeepsNuoNuoDownloadInvoiceLinkAsDirectDownload() {
        let raw =
            """
            Subject: 您收到一张【示例市示例加油站有限公司】开具的发票
            From: invoice@example.com
            Date: Sun, 06 Jul 2026 19:25:00 +0800
            Content-Type: text/html; charset=UTF-8

            <a href="https://nnfp.jss.com.cn/abc123=example">下载发票</a>
            <a href="https://fp.nuonuo.com/#/">诺诺发票</a>
            """

        let mail = MIMEParser.parse(uid: 14, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .invoiceLink)
        XCTAssertEqual(resources.first?.name, "下载发票")
    }

    func testSkipsAppleWWDCDesignKitPDFLink() {
        let raw =
            """
            Subject: 开发者你好：下载最新设计套件，报名参加 WWDC26 活动。
            From: Apple Developer <developer@insideapple.apple.com>
            Date: Wed, 08 Jul 2026 09:00:00 +0800
            Content-Type: text/html; charset=UTF-8

            <a href="https://developer.apple.com/design/downloads/design-resources.pdf">下载设计套件</a>
            """

        let mail = MIMEParser.parse(uid: 16, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertTrue(resources.isEmpty)
    }

    func testKeepsOFDInvoiceAsDirectDownloadLink() {
        let raw =
            """
            Subject: 您的发票已开具
            From: invoice@example.com
            Date: Thu, 09 Jul 2026 10:00:00 +0800
            Content-Type: text/html; charset=UTF-8

            <a href="https://efp.example.com/download/100000000009.ofd">下载发票</a>
            """

        let mail = MIMEParser.parse(uid: 17, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.kind, .invoiceLink)
    }

    func testSkipsHomepageWebEntryLink() {
        let raw =
            """
            Subject: 您的发票已开具
            From: invoice@example.com
            Date: Thu, 09 Jul 2026 10:00:00 +0800
            Content-Type: text/html; charset=UTF-8

            <a href="https://fp.nuonuo.com/#/">诺诺发票</a>
            """

        let mail = MIMEParser.parse(uid: 18, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertTrue(resources.isEmpty)
    }

    func testDistinguishesMultiFormatArchiveLinksBySameEmail() {
        let raw =
            """
            Subject: 携程: 电子报销凭证
            From: Ctrip <ENGLISH_FLIGHT_SUPPORT@CTRIP.COM>
            Date: Wed, 08 Jul 2026 13:35:00 +0800
            Content-Type: text/html; charset=UTF-8

            不同凭证类型支持下载的格式有所不同。<br/>【PDF 格式文件】→ <a href="https://file.c-ctrip.com/file/temp/66288900.zip?s=030201aa11">点击立即获取！</a><br/>【OFD 格式文件】→ <a href="https://file.c-ctrip.com/file/temp/66288900.zip?s=030201bb22">点击立即获取！</a><br/>【XML 格式文件】→ <a href="https://file.c-ctrip.com/file/temp/66288900.zip?s=030201cc33">点击立即获取！</a>
            """

        let mail = MIMEParser.parse(uid: 19, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertEqual(resources.count, 3)
        XCTAssertEqual(Set(resources.map(\.name)), ["PDF 格式文件", "OFD 格式文件", "XML 格式文件"])
        XCTAssertTrue(resources.allSatisfy { $0.kind == .archiveLink })
    }

    func testGroupsSameEmailMultiFormatLinksIntoOneRowWithAlternates() {
        let raw =
            """
            Subject: 携程: 电子报销凭证
            From: Ctrip <ENGLISH_FLIGHT_SUPPORT@CTRIP.COM>
            Date: Wed, 08 Jul 2026 13:35:00 +0800
            Content-Type: text/html; charset=UTF-8

            不同凭证类型支持下载的格式有所不同。<br/>【PDF 格式文件】→ <a href="https://file.c-ctrip.com/file/temp/66288900.zip?s=030201aa11">点击立即获取！</a><br/>【OFD 格式文件】→ <a href="https://file.c-ctrip.com/file/temp/66288900.zip?s=030201bb22">点击立即获取！</a><br/>【XML 格式文件】→ <a href="https://file.c-ctrip.com/file/temp/66288900.zip?s=030201cc33">点击立即获取！</a>
            """

        let mail = MIMEParser.parse(uid: 20, data: Data(raw.utf8))
        let resources = InvoiceResourceNormalizer.normalize(InvoiceClassifier.resources(from: mail))

        XCTAssertEqual(resources.count, 1)
        XCTAssertEqual(resources.first?.name, "PDF 格式文件")
        XCTAssertEqual(resources.first?.alternates.map(\.name), ["OFD 格式文件", "XML 格式文件"])
    }

    func testExtractsSummedAmountFromZIPpedPDFs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = folder.appendingPathComponent("first.pdf")
        let second = folder.appendingPathComponent("second.pdf")
        let zip = folder.appendingPathComponent("invoices.zip")
        try makePDFData(text: "价税合计（大写） 叁拾壹圆整 ¥31.00\n（小写）").write(to: first)
        try makePDFData(text: "价税合计（大写） 肆拾肆圆整 ¥44.00\n（小写）").write(to: second)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-j", zip.path, first.path, second.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        XCTAssertEqual(InvoiceClassifier.amount(fromFileAt: zip), "75.00")
    }

    func testSkipsBankStatementPDFAttachment() {
        let pdfData = Data("%PDF-statement".utf8).base64EncodedString()
        let raw =
            """
            Subject: =?UTF-8?B?5bel5ZWG6ZO26KGM5Y6G5Y+y5piO57uGKOeUs+ivt+WNleWPtzogMDAwMDAwMDAwMDAwMDAwMDAwMDAp?=
            From: =?UTF-8?B?5Lit5Zu95bel5ZWG6ZO26KGM?= <webmaster@icbc.com.cn>
            Date: Fri, 10 Jul 2026 13:37:00 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/plain; charset=UTF-8

            您申请的历史明细已生成，请查收附件。
            --b1
            Content-Type: application/pdf; name="statement.pdf"
            Content-Disposition: attachment; filename*=UTF-8''%E5%B7%A5%E5%95%86%E9%93%B6%E8%A1%8C%E5%8E%86%E5%8F%B2%E6%98%8E%E7%BB%86.pdf
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 21, data: Data(raw.utf8))
        let resources = InvoiceClassifier.resources(from: mail)

        XCTAssertTrue(resources.isEmpty, "银行流水 PDF 不是发票，不应被收录")
    }

    func testSkipsFeeScheduleThatOnlyMentionsInvoices() {
        let pdfData = makePDFData(text: "示例公司收费标准说明\n如需发票，请在还车后申请开具。").base64EncodedString()
        let raw =
            """
            Subject: 转发：【申请微信支付分】-汽车租赁免押租车
            From: weixinpay_scoreBD <weixinpay_scorebd@tencent.com>
            Date: Fri, 17 Jul 2026 11:23:00 +0800
            Content-Type: multipart/mixed; boundary="b1"

            --b1
            Content-Type: text/plain; charset=UTF-8

            请查收申请材料。
            --b1
            Content-Type: application/pdf; name="07-fee-schedule.pdf"
            Content-Disposition: attachment; filename*=UTF-8''07-%E7%A4%BA%E4%BE%8B%E6%94%B6%E8%B4%B9%E6%A0%87%E5%87%86%E8%AF%B4%E6%98%8E.pdf
            Content-Transfer-Encoding: base64

            \(pdfData)
            --b1--
            """

        let mail = MIMEParser.parse(uid: 25, data: Data(raw.utf8))

        XCTAssertTrue(InvoiceClassifier.resources(from: mail).isEmpty)
    }

    func testDeduplicatesPDFByContentAndSortsByReceivedDate() {
        let older = Date(timeIntervalSince1970: 100)
        let newer = Date(timeIntervalSince1970: 200)
        let newest = Date(timeIntervalSince1970: 300)
        let duplicateData = Data("%PDF-same".utf8)
        let otherData = Data("%PDF-other".utf8)

        let resources = InvoiceResourceNormalizer.normalize([
            InvoiceResource(uid: 1, subject: "旧重复", from: "", date: "", receivedAt: older, kind: .pdfAttachment, name: "a.pdf", url: nil, attachmentData: duplicateData),
            InvoiceResource(uid: 3, subject: "最新", from: "", date: "", receivedAt: newest, kind: .pdfAttachment, name: "b.pdf", url: nil, attachmentData: otherData),
            InvoiceResource(uid: 2, subject: "新重复", from: "", date: "", receivedAt: newer, kind: .pdfAttachment, name: "a.pdf", url: nil, attachmentData: duplicateData)
        ])

        XCTAssertEqual(resources.map(\.uid), [3, 2])
    }

    private func makePDFData(text: String) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 320, height: 180)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            return Data()
        }

        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(
            in: CGRect(x: 24, y: 80, width: 260, height: 80),
            withAttributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}

import Foundation
import PDFKit

public enum InvoiceClassifier {
    private static let invoiceKeywords = [
        "发票", "电子发票", "数电票", "全电", "开票", "票据", "凭证", "报销凭证", "行程单", "增值税", "税务",
        "invoice", "fapiao", "dzfp"
    ]
    // 太短，private / reservation 里都有 vat，必须是独立的词。
    private static let shortInvoiceKeywords = #"(?<![a-z0-9])(?:vat|ofd)(?![a-z0-9])"#

    private static let invoiceLinkKeywords = [
        "invoice", "fapiao", "dzfp", "fpdm", "fphm", "einvoice", "发票"
    ]

    public static func resources(from mail: ParsedMail) -> [InvoiceResource] {
        let mailLooksLikeInvoice = isInvoiceMail(mail)
        var resources: [InvoiceResource] = []
        var seen = Set<String>()

        // 只收发票类邮件的附件——银行流水、合同这类带 PDF 的邮件不算。
        let candidates = mailLooksLikeInvoice ? mail.attachments.filter { !isExplicitlyNonInvoiceDocument($0) } : []
        let pdfs = candidates.filter(isPDF)
        // 同一张票常同时附 PDF 和 OFD，有 PDF 就不再收 OFD，免得重复算钱。
        let documents = pdfs.isEmpty ? candidates.filter { hasExtension("ofd", $0) } : pdfs
        let archives = candidates.filter { !isPDF($0) && hasExtension("zip", $0) }
        for attachment in documents + archives {
            resources.append(
                InvoiceResource(
                    uid: mail.uid,
                    subject: mail.subject,
                    from: mail.from,
                    date: mail.date,
                    receivedAt: mail.receivedAt,
                    kind: isPDF(attachment) ? .pdfAttachment : .fileAttachment,
                    name: attachment.filename,
                    amount: amount(from: attachment),
                    url: nil,
                    attachmentData: attachment.data
                )
            )
        }

        for link in mail.links where (isPDFDownloadLink(link) || isOFDDownloadLink(link)) && (mailLooksLikeInvoice || isInvoiceLink(link)) {
            guard !isNonPDFInvoiceLink(link), seen.insert(link.url.absoluteString).inserted else { continue }
            resources.append(
                InvoiceResource(
                    uid: mail.uid,
                    subject: mail.subject,
                    from: mail.from,
                    date: mail.date,
                    receivedAt: mail.receivedAt,
                    kind: .invoiceLink,
                    name: linkName(link),
                    url: link.url,
                    attachmentData: nil
                )
            )
        }

        for link in mail.links where isArchiveDownloadLink(link) && (mailLooksLikeInvoice || isInvoiceLink(link)) {
            guard seen.insert(link.url.absoluteString).inserted else { continue }
            resources.append(
                InvoiceResource(
                    uid: mail.uid,
                    subject: mail.subject,
                    from: mail.from,
                    date: mail.date,
                    receivedAt: mail.receivedAt,
                    kind: .archiveLink,
                    name: archiveLinkName(link),
                    url: link.url,
                    attachmentData: nil
                )
            )
        }

        for link in mail.links where isInvoiceWebEntryLink(link) && (mailLooksLikeInvoice || isInvoiceLink(link)) {
            guard !isNonPDFInvoiceLink(link), seen.insert(link.url.absoluteString).inserted else { continue }
            let kind: InvoiceResourceKind = isDirectResolvableWebEntry(link) ? .invoiceLink : .webEntry
            resources.append(
                InvoiceResource(
                    uid: mail.uid,
                    subject: mail.subject,
                    from: mail.from,
                    date: mail.date,
                    receivedAt: mail.receivedAt,
                    kind: kind,
                    name: linkName(link),
                    url: link.url,
                    attachmentData: nil
                )
            )
        }

        if let mailAmount = invoiceAmount(in: mail) {
            assign(mailAmount, to: &resources)
        }
        return resources
    }

    /// 邮件正文里的总额整封信只算一次：归最像发票本体的那一行（附件 > 直链 > 压缩包 > 网页入口）和它折叠的其它格式。
    /// 最像的有好几行时不知道归谁就留空，等预取或下载后按各自文件补；网页入口没法补，归第一行。
    private static func assign(_ mailAmount: String, to resources: inout [InvoiceResource]) {
        func rank(_ resource: InvoiceResource) -> Int {
            switch resource.kind {
            case .pdfAttachment: return 0
            case .fileAttachment: return resource.name.lowercased().hasSuffix(".ofd") ? 0 : 2
            case .invoiceLink: return 1
            case .archiveLink: return 2
            case .webEntry: return 3
            }
        }
        let rows = InvoiceResourceNormalizer.normalize(resources)
        guard let best = rows.map(rank).min() else { return }
        let candidates = rows.filter { rank($0) == best }
        guard let owner = candidates.first, candidates.count == 1 || owner.kind == .webEntry else { return }
        let ids = Set([owner.id] + owner.alternates.map(\.id))
        for index in resources.indices where ids.contains(resources[index].id) && resources[index].amount == nil {
            resources[index].amount = mailAmount
        }
    }

    public static func isInvoiceMail(_ mail: ParsedMail) -> Bool {
        let haystack = [
            mail.subject,
            mail.from,
            mail.bodyText,
            mail.attachments.map(\.filename).joined(separator: " ")
        ].joined(separator: " ").lowercased()
        if mentionsInvoice(haystack) {
            return true
        }
        return mentionsInvoice(mail.attachments.compactMap(Self.attachmentText).joined(separator: " ").lowercased())
    }

    private static func mentionsInvoice(_ lowercasedText: String) -> Bool {
        invoiceKeywords.contains(where: lowercasedText.contains)
            || lowercasedText.range(of: shortInvoiceKeywords, options: .regularExpression) != nil
    }

    public static func amount(from attachment: MailAttachment) -> String? {
        let text = [attachment.filename, attachmentText(attachment) ?? ""].joined(separator: " ")
        return firstAmount(in: text)
    }

    public static func amount(fromFileAt file: URL) -> String? {
        if file.pathExtension.lowercased() == "zip" {
            return amount(fromZIPAt: file)
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        let mimeType = file.pathExtension.lowercased() == "pdf" ? "application/pdf" : "application/octet-stream"
        return amount(from: MailAttachment(filename: file.lastPathComponent, mimeType: mimeType, data: data))
    }

    private static func isPDF(_ attachment: MailAttachment) -> Bool {
        attachment.mimeType.lowercased().contains("pdf")
            || attachment.filename.lowercased().hasSuffix(".pdf")
    }

    private static func hasExtension(_ fileExtension: String, _ attachment: MailAttachment) -> Bool {
        attachment.filename.lowercased().hasSuffix(".\(fileExtension)")
    }

    private static func isExplicitlyNonInvoiceDocument(_ attachment: MailAttachment) -> Bool {
        attachment.filename.contains("收费标准说明")
    }

    private static func isInvoiceLink(_ link: MailLink) -> Bool {
        let value = linkText(link)
        return invoiceLinkKeywords.contains { value.contains($0) }
    }

    private static func isPDFDownloadLink(_ link: MailLink) -> Bool {
        let value = linkText(link)
        return value.contains("pdf") && !isArchiveDownloadLink(link) && !isHelpLink(link)
    }

    /// "如何查看PDF发票""PDF阅读器下载"这类说明链接不是发票；真指向文件的不算。
    private static func isHelpLink(_ link: MailLink) -> Bool {
        guard !["pdf", "ofd"].contains(link.url.pathExtension.lowercased()) else { return false }
        return ["如何", "怎么", "怎样", "说明", "教程", "指南", "帮助", "阅读器", "常见问题"].contains(where: link.label.contains)
    }

    private static func isOFDDownloadLink(_ link: MailLink) -> Bool {
        link.url.path.lowercased().hasSuffix(".ofd")
    }

    private static func isArchiveDownloadLink(_ link: MailLink) -> Bool {
        let path = link.url.path.lowercased()
        return path.hasSuffix(".zip")
    }

    private static func isInvoiceWebEntryLink(_ link: MailLink) -> Bool {
        guard !isKnownPermissionBlockedWebEntry(link), !isHomepageLink(link) else { return false }
        let label = link.label.lowercased()
        guard !label.isEmpty else { return false }
        // 只看对象词，不再要求动作词——宁可多列一行手动"打开"，也不漏发票。
        return ["发票", "凭证", "报销", "票据", "行程单"].contains { label.contains($0) }
    }

    private static func isDirectResolvableWebEntry(_ link: MailLink) -> Bool {
        guard let host = link.url.host?.lowercased() else { return false }
        return host == "nnfp.jss.com.cn"
    }

    private static func isKnownPermissionBlockedWebEntry(_ link: MailLink) -> Bool {
        guard let host = link.url.host?.lowercased() else { return false }
        let path = link.url.path.lowercased()
        return host.hasSuffix("ctrip.com")
            && path == "/webapp/nfesdelivery/delivery/detail.html"
    }

    private static func isHomepageLink(_ link: MailLink) -> Bool {
        let path = link.url.path
        return path.isEmpty || path == "/"
    }

    private static func isNonPDFInvoiceLink(_ link: MailLink) -> Bool {
        let value = linkText(link)
        return !value.contains("pdf") && value.contains("xml")
    }

    private static func linkText(_ link: MailLink) -> String {
        [link.url.absoluteString, link.label].joined(separator: " ").lowercased()
    }

    private static func linkName(_ link: MailLink) -> String {
        if !link.contextHint.isEmpty {
            return link.label.isEmpty ? link.contextHint : "\(link.contextHint) \(link.label)"
        }
        if !link.label.isEmpty {
            return link.label
        }
        return link.url.lastPathComponent.isEmpty ? link.url.host ?? "发票链接" : link.url.lastPathComponent
    }

    private static func archiveLinkName(_ link: MailLink) -> String {
        if !link.contextHint.isEmpty {
            return link.contextHint
        }
        return link.url.lastPathComponent.isEmpty ? linkName(link) : link.url.lastPathComponent
    }

    private static func invoiceAmount(in mail: ParsedMail) -> String? {
        let text = ([
            mail.subject,
            mail.bodyText,
            mail.attachments.map(\.filename).joined(separator: " ")
        ] + mail.attachments.compactMap(attachmentText)).joined(separator: " ")

        return firstAmount(in: text, allowBareCurrency: false)
    }

    private static func attachmentText(_ attachment: MailAttachment) -> String? {
        if isPDF(attachment) {
            return PDFDocument(data: attachment.data)?.pageStrings
        }

        let filename = attachment.filename.lowercased()
        let mimeType = attachment.mimeType.lowercased()
        guard filename.hasSuffix(".xml") || mimeType.contains("xml") || mimeType.contains("text") else {
            return nil
        }
        return String(data: attachment.data, encoding: .utf8)
            ?? String(data: attachment.data, encoding: .unicode)
            ?? String(data: attachment.data, encoding: .utf16)
            ?? String(data: attachment.data, encoding: .isoLatin1)
    }

    private static func firstAmount(in text: String, allowBareCurrency: Bool = true) -> String? {
        var patterns = [
            #"(?i)<[^>]*(?:TaxInclusiveTotalAmount|TotalTaxIncludedAmount|AmountInFigures|TotalAmount|Jshj|价税合计|合计金额|发票金额)[^>]*>\s*[￥¥]?\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)"#,
            #"价税合计[\s\S]{0,80}[￥¥]\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)"#,
            #"(?:发票金额|价税合计小写|价税合计|合计金额|金额小写|小写金额)[^0-9￥¥]{0,16}[￥¥]?\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)"#
        ]
        if allowBareCurrency {
            patterns.append(#"[￥¥]\s*[-－−]?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)"#)
        }
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
                  let range = Range(match.range(at: 1), in: text) else {
                continue
            }
            let amount = normalizedAmount(String(text[range]))
            return hasMinusSign(before: range.lowerBound, in: text) ? "-\(amount)" : amount
        }
        return nil
    }

    /// 红字发票写成 `¥-128.00` 或 `-¥128.00`。"发票-¥128" 这种紧跟文字的横杠是分隔符，不算负号。
    private static func hasMinusSign(before index: String.Index, in text: String) -> Bool {
        String(text[..<index].suffix(8)).range(
            of: #"(?:[￥¥]\s*[-－−]\s*|(?:^|[^\p{L}\p{N}_])[-－−](?:[￥¥]\s*)?)$"#,
            options: .regularExpression
        ) != nil
    }

    private static func normalizedAmount(_ value: String) -> String {
        let cleaned = value.replacingOccurrences(of: ",", with: "")
        guard let number = Double(cleaned) else { return cleaned }
        return String(format: "%.2f", number)
    }

    private static func amount(fromZIPAt file: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", file.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { return nil }

        let amounts = pdfChunks(in: data).compactMap {
            amount(from: MailAttachment(filename: "invoice.pdf", mimeType: "application/pdf", data: $0))
        }
        return summedAmount(amounts)
    }

    private static func pdfChunks(in data: Data) -> [Data] {
        let marker = Data("%PDF-".utf8)
        var starts: [Data.Index] = []
        var searchStart = data.startIndex

        while let range = data.range(of: marker, in: searchStart..<data.endIndex) {
            starts.append(range.lowerBound)
            searchStart = range.upperBound
        }

        return starts.enumerated().map { index, start -> Data in
            let end = index + 1 < starts.count ? starts[index + 1] : data.endIndex
            return Data(data[start..<end])
        }
    }

    private static func summedAmount(_ amounts: [String]) -> String? {
        let numbers = amounts.compactMap { Double($0.replacingOccurrences(of: ",", with: "")) }
        guard !numbers.isEmpty else { return nil }
        return String(format: "%.2f", numbers.reduce(0, +))
    }
}

private extension PDFDocument {
    var pageStrings: String {
        (0..<pageCount)
            .compactMap { page(at: $0)?.string }
            .joined(separator: "\n")
    }
}

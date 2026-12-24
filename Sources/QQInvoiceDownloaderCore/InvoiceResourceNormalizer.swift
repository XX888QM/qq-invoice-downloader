import CryptoKit
import Foundation

public enum InvoiceResourceNormalizer {
    public static func normalize(_ resources: [InvoiceResource]) -> [InvoiceResource] {
        var resourcesByKey: [String: InvoiceResource] = [:]
        var order: [String] = []
        for resource in resources {
            let key = key(for: resource)
            if let existing = resourcesByKey[key] {
                if isNewer(resource, than: existing) {
                    resourcesByKey[key] = resource
                }
            } else {
                resourcesByKey[key] = resource
                order.append(key)
            }
        }
        // 保持邮件里的先后顺序，一封多票时才能把第 N 个 PDF 和第 N 个 OFD 配成一对。
        return sorted(groupByEmail(order.compactMap { resourcesByKey[$0] }))
    }

    // 只合并同一张票的不同拿法；多个 PDF 附件、同一种按钮出现多次都可能是不同发票，必须分别保留。
    private static func groupByEmail(_ resources: [InvoiceResource]) -> [InvoiceResource] {
        var order: [Int] = []
        var byUID: [Int: [InvoiceResource]] = [:]
        for resource in resources {
            if byUID[resource.uid] == nil { order.append(resource.uid) }
            byUID[resource.uid, default: []].append(resource)
        }
        return order.flatMap { uid -> [InvoiceResource] in
            let options = byUID[uid] ?? []
            // 带 alternates 的是从缓存恢复、已经分好组的，再分一次会把拆开的票又合回去。
            guard options.count > 1, options.allSatisfy(\.alternates.isEmpty),
                  shouldGroupAsAlternateFormats(options) else { return options }
            return splitByInvoice(options).map(fold)
        }
    }

    private static func fold(_ options: [InvoiceResource]) -> InvoiceResource {
        var options = options.sorted { formatPreferenceRank($0) < formatPreferenceRank($1) }
        var primary = options.removeFirst()
        if primary.url == nil {
            primary.url = options.first(where: { $0.url != nil })?.url
        }
        primary.alternates = options
        return primary
    }

    /// 同一种链接第 N 次出现，算这封邮件的第 N 张票；附件和网页入口都归第一张。
    /// shortcut: 靠"按钮文字相同或都是文件直链"判断，两张票按钮文字不同又不是直链时仍会折叠成一行。
    private static func splitByInvoice(_ options: [InvoiceResource]) -> [[InvoiceResource]] {
        var occurrences: [String: Int] = [:]
        var invoices: [[InvoiceResource]] = []
        for option in options {
            var index = 0
            if option.kind == .invoiceLink || option.kind == .archiveLink {
                let signature = linkSignature(option)
                index = occurrences[signature, default: 0]
                occurrences[signature] = index + 1
            }
            if index == invoices.count { invoices.append([]) }
            invoices[index].append(option)
        }
        return invoices
    }

    /// 去掉编号后的"这是哪种拿法"：`发票1.pdf` 和 `发票2.pdf` 相同，`PDF 下载` 和 `OFD 下载` 不同。
    private static func linkSignature(_ resource: InvoiceResource) -> String {
        if let fileExtension = resource.url?.pathExtension.lowercased(), ["pdf", "ofd"].contains(fileExtension) {
            return "file:\(fileExtension)"
        }
        return "\(formatMarker(resource) ?? ""):\(resource.name.filter(\.isLetter))"
    }

    private static func shouldGroupAsAlternateFormats(_ resources: [InvoiceResource]) -> Bool {
        // 同一封邮件里"1 个 PDF/OFD 附件 + 若干发票直链/网页入口"基本就是同一张票的多种拿法，合成一行，
        // 否则列表出重复行、选中合计把这张票算多遍。多个 PDF 附件才可能是多张不同的票。
        let attachmentCount = resources.filter(isInvoiceFile).count
        if attachmentCount == 1,
           resources.allSatisfy({ isInvoiceFile($0) || $0.kind == .invoiceLink || $0.kind == .webEntry }) {
            return true
        }
        guard attachmentCount == 0 else { return false }
        let formats = resources.compactMap(formatMarker)
        if formats.count == resources.count && Set(formats).count > 1 {
            return true
        }
        if resources.contains(where: { $0.kind == .invoiceLink }) &&
           resources.allSatisfy({ $0.kind == .invoiceLink || $0.kind == .webEntry }) {
            return true
        }
        return false
    }

    private static func isInvoiceFile(_ resource: InvoiceResource) -> Bool {
        resource.kind == .pdfAttachment
            || resource.kind == .fileAttachment && resource.name.lowercased().hasSuffix(".ofd")
    }

    private static func formatMarker(_ resource: InvoiceResource) -> String? {
        let value = "\(resource.name) \(resource.url?.absoluteString ?? "")".lowercased()
        return ["pdf", "ofd", "xml"].first(where: value.contains)
    }

    private static func formatPreferenceRank(_ resource: InvoiceResource) -> Int {
        if resource.kind == .pdfAttachment { return 0 }
        if resource.kind == .webEntry { return resource.requiresWeChat ? 6 : 5 }
        let haystack = "\(resource.name) \(resource.url?.absoluteString ?? "")".lowercased()
        if haystack.contains("pdf") { return 1 }
        if haystack.contains("ofd") { return 2 }
        if haystack.contains("xml") { return 3 }
        return 4
    }

    static func key(for resource: InvoiceResource) -> String {
        switch resource.kind {
        case .pdfAttachment, .fileAttachment:
            if let contentHash = resource.resolvedContentHash {
                return "pdf:\(contentHash)"
            }
            if let data = resource.attachmentData {
                return "pdf:\(sha256Hex(data))"
            }
            return "pdf-name:\(resource.name.lowercased())"
        case .invoiceLink, .archiveLink, .webEntry:
            var components = resource.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            components?.fragment = nil
            return "\(resource.kind.rawValue):\((components?.url?.absoluteString ?? resource.url?.absoluteString ?? resource.name).lowercased())"
        }
    }

    static func sorted(_ resources: [InvoiceResource]) -> [InvoiceResource] {
        resources.sorted { lhs, rhs in
            let lhsDate = lhs.receivedAt ?? .distantPast
            let rhsDate = rhs.receivedAt ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            if lhs.uid != rhs.uid {
                return lhs.uid > rhs.uid
            }
            return lhs.name < rhs.name
        }
    }

    static func isNewer(_ lhs: InvoiceResource, than rhs: InvoiceResource) -> Bool {
        let lhsDate = lhs.receivedAt ?? .distantPast
        let rhsDate = rhs.receivedAt ?? .distantPast
        if lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        return lhs.uid > rhs.uid
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

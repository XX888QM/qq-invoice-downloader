import CryptoKit
import Foundation

public struct MailCredentials: Codable, Equatable, Sendable {
    public var email: String
    public var authCode: String

    public init(email: String, authCode: String) {
        self.email = email
        self.authCode = authCode
    }
}

public struct MailAttachment: Equatable, Sendable {
    public var filename: String
    public var mimeType: String
    public var data: Data

    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }
}

public struct MailLink: Equatable, Sendable {
    public var url: URL
    public var label: String
    public var contextHint: String

    public init(url: URL, label: String = "", contextHint: String = "") {
        self.url = url
        self.label = label
        self.contextHint = contextHint
    }
}

public struct ParsedMail: Equatable, Sendable {
    public var uid: Int
    public var subject: String
    public var from: String
    public var date: String
    public var receivedAt: Date?
    public var bodyText: String
    public var attachments: [MailAttachment]
    public var links: [MailLink]

    public init(
        uid: Int,
        subject: String,
        from: String,
        date: String,
        receivedAt: Date? = nil,
        bodyText: String,
        attachments: [MailAttachment],
        links: [MailLink]
    ) {
        self.uid = uid
        self.subject = subject
        self.from = from
        self.date = date
        self.receivedAt = receivedAt
        self.bodyText = bodyText
        self.attachments = attachments
        self.links = links
    }
}

public struct RawMailMessage: Equatable, Sendable {
    public var uid: Int
    public var data: Data
    public var receivedAt: Date?

    public init(uid: Int, data: Data, receivedAt: Date?) {
        self.uid = uid
        self.data = data
        self.receivedAt = receivedAt
    }
}

public enum InvoiceResourceKind: String, Equatable, Sendable {
    case pdfAttachment = "PDF附件"
    case fileAttachment = "附件"
    case invoiceLink = "发票链接"
    case archiveLink = "压缩包链接"
    case webEntry = "网页入口"

    var isAttachment: Bool { self == .pdfAttachment || self == .fileAttachment }
}

public enum DownloadState: Equatable, Sendable {
    case idle
    case downloading
    case saved(String)
    case failed(String)

    public var label: String {
        switch self {
        case .idle:
            return "待下载"
        case .downloading:
            return "下载中"
        case .saved:
            return "已下载"
        case .failed:
            return "失败"
        }
    }
}

public struct InvoiceResource: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var uid: Int
    public var subject: String
    public var from: String
    public var date: String
    public var receivedAt: Date?
    public var kind: InvoiceResourceKind
    public var name: String
    public var amount: String?
    public var url: URL?
    public var attachmentData: Data?
    public var contentHash: String?
    public var status: DownloadState
    /// 同一封邮件里的其它格式选项（如 PDF/OFD/XML）。仅在顶层出现，元素自身的 alternates 恒为空。
    public var alternates: [InvoiceResource]

    public init(
        id: UUID = UUID(),
        uid: Int,
        subject: String,
        from: String,
        date: String,
        receivedAt: Date? = nil,
        kind: InvoiceResourceKind,
        name: String,
        amount: String? = nil,
        url: URL?,
        attachmentData: Data?,
        contentHash: String? = nil,
        status: DownloadState = .idle,
        alternates: [InvoiceResource] = []
    ) {
        self.id = id
        self.uid = uid
        self.subject = subject
        self.from = from
        self.date = date
        self.receivedAt = receivedAt
        // 扫描和旧缓存恢复共用此入口；微信小程序短链不是文件直链。
        self.kind = !kind.isAttachment && Self.isWeChatEntryURL(url) ? .webEntry : kind
        self.name = name
        self.amount = amount
        self.url = url
        self.attachmentData = attachmentData
        self.contentHash = contentHash
        self.status = status
        self.alternates = alternates
    }

    public var resolvedContentHash: String? {
        contentHash ?? attachmentData.map {
            SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()
        }
    }

    public var requiresWeChat: Bool {
        kind == .webEntry && Self.isWeChatEntryURL(url)
    }

    private static func isWeChatEntryURL(_ url: URL?) -> Bool {
        guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased() else { return false }
        return host == "wxmpurl.cn" || host == "wxaurl.cn"
    }
}

public struct ScanProgress: Equatable, Sendable {
    public var scanned: Int
    public var total: Int
    public var found: Int
    public var currentSubject: String
    /// 因为超过单次扫描上限而没扫的更早邮件数量，正常为 0。
    public var skipped: Int
    /// 读不出来、被单独跳过的邮件数量，正常为 0。
    public var failed: Int
    /// 结果集有变化时携带最新归一化快照（让 UI 边扫边显示），无变化时为 nil。
    public var results: [InvoiceResource]?

    public init(
        scanned: Int = 0,
        total: Int = 0,
        found: Int = 0,
        currentSubject: String = "",
        skipped: Int = 0,
        failed: Int = 0,
        results: [InvoiceResource]? = nil
    ) {
        self.scanned = scanned
        self.total = total
        self.found = found
        self.currentSubject = currentSubject
        self.skipped = skipped
        self.failed = failed
        self.results = results
    }
}

public extension InvoiceResource {
    var persistentKey: String {
        InvoiceResourceNormalizer.key(for: self)
    }
}

public extension Array where Element == InvoiceResource {
    /// 按收件时间倒序，和扫描结果的排序规则一致。
    func sortedByReceivedDate() -> [InvoiceResource] {
        InvoiceResourceNormalizer.sorted(self)
    }
}

public enum MailSender {
    /// 从 From 头里取商家名：`滴滴出行 <no-reply@didi.com>` → `滴滴出行`。
    /// 没有显示名就退回邮箱用户名，再退回域名，都没有才算未知。
    public static func displayName(from header: String) -> String {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return unknown }

        guard let open = trimmed.lastIndex(of: "<") else {
            return localPart(of: trimmed)
        }
        let name = trimmed[..<open]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if !name.isEmpty { return name }
        return localPart(of: String(trimmed[trimmed.index(after: open)...].prefix { $0 != ">" }))
    }

    static let unknown = "未知发件人"

    private static func localPart(of address: String) -> String {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = value.firstIndex(of: "@") else {
            return value.isEmpty ? unknown : value
        }
        let local = String(value[..<at])
        return local.isEmpty ? String(value[value.index(after: at)...]) : local
    }
}

public extension InvoiceResource {
    /// 列表和侧边栏按商家聚合用的显示名。
    var merchant: String {
        MailSender.displayName(from: from)
    }

    /// 头像上的单字标记。
    var merchantInitial: String {
        merchant.first.map { String($0).uppercased() } ?? "?"
    }
}

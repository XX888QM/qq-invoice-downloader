import Foundation

public enum InvoiceDownloader {
    struct RemoteFetch: Equatable {
        var data: Data
        var url: URL
        var suggestedFilename: String?
    }

    public static func save(_ resource: InvoiceResource, to folder: URL) async throws -> URL {
        try await save(resource, to: folder, fetch: fetchViaURLSession)
    }

    static func save(
        _ resource: InvoiceResource,
        to folder: URL,
        fetch: (URL) async throws -> RemoteFetch
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        switch resource.kind {
        case .pdfAttachment, .fileAttachment:
            guard let data = resource.attachmentData, !data.isEmpty else {
                throw DownloadError.missingAttachmentData
            }
            let fileExtension = resource.kind == .pdfAttachment
                ? "pdf"
                : URL(fileURLWithPath: resource.name).pathExtension
            let filename = uniqueFilename(
                base: preferredDownloadFilename(resource: resource, fileExtension: fileExtension),
                in: folder
            )
            let target = folder.appendingPathComponent(filename)
            try data.write(to: target, options: .atomic)
            return target

        case .invoiceLink, .archiveLink, .webEntry:
            if resource.kind == .invoiceLink, let data = resource.attachmentData {
                let fileExtension = resource.url?.pathExtension.lowercased() == "ofd" ? "ofd" : "pdf"
                let filename = preferredDownloadFilename(resource: resource, fileExtension: fileExtension)
                try validateDownloadedPayload(data, kind: .invoiceLink, filename: filename)
                let target = folder.appendingPathComponent(uniqueFilename(base: filename, in: folder))
                try data.write(to: target, options: .atomic)
                return target
            }
            guard let url = resource.url else {
                throw DownloadError.missingURL
            }
            if resource.kind == .webEntry {
                let resolved = try await resolvedWebEntry(from: url, fetch: fetch)
                let savedKind = validationKind(for: resolved.data, url: resolved.url)
                try validateDownloadedPayload(resolved.data, kind: savedKind, filename: resolved.url.lastPathComponent)
                return try writeDownloaded(
                    resolved.data,
                    resource: resource,
                    suggested: resolved.suggestedFilename,
                    sourceURL: resolved.url,
                    folder: folder
                )
            }
            let fileURL = secureURL(try await resolvedFileURL(from: secureURL(url)) ?? url)
            var request = URLRequest(url: fileURL)
            request.setValue("Mozilla/5.0 AppleWebKit/605.1.15 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            request.setValue("application/pdf, application/ofd, application/octet-stream, */*", forHTTPHeaderField: "Accept")
            let (tempURL, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw DownloadError.httpStatus(http.statusCode)
            }
            let payload = try Data(contentsOf: tempURL, options: .mappedIfSafe)
            try validateDownloadedPayload(payload, kind: resource.kind, filename: fileURL.lastPathComponent)
            let suggested = repairLatin1Mojibake(response.suggestedFilename)
            let isPDF = payload.starts(with: Data("%PDF-".utf8))
            let isArchive = isZIP(payload)
            let isOFDLink = fileURL.pathExtension.lowercased() == "ofd"
            let fileExtension: String
            if isPDF {
                fileExtension = "pdf"
            } else if isArchive, isOFDLink {
                fileExtension = "ofd"
            } else if isArchive {
                fileExtension = "zip"
            } else {
                fileExtension = fileURL.pathExtension.isEmpty ? "pdf" : fileURL.pathExtension
            }
            let filename = uniqueFilename(
                base: preferredDownloadFilename(
                    resource: resource,
                    suggested: suggested,
                    url: fileURL,
                    fileExtension: fileExtension
                ),
                in: folder
            )
            let target = folder.appendingPathComponent(filename)

            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.moveItem(at: tempURL, to: target)
            return target
        }
    }

    public static func defaultDownloadFolder() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QQ发票", isDirectory: true)
    }

    // 有些服务器在 Content-Disposition 里直接放原始 UTF-8 文件名（没按 RFC 5987 编码），
    // Foundation 按老式 HTTP 头规范当 Latin-1 解出来就成了乱码。按 Latin-1 编码回字节、
    // 再按 UTF-8 解码一次就能还原；如果本来就是正常文件名，这个往返是无损的（结果不变就不采用）。
    static func repairLatin1Mojibake(_ name: String?) -> String? {
        guard let name,
              let latin1Bytes = name.data(using: .isoLatin1),
              let repaired = String(data: latin1Bytes, encoding: .utf8),
              repaired != name else {
            return name
        }
        return repaired
    }

    /// 按钮文案（“发票PDF文件下载”）不能当文件名；附件用原名，链接优先下载头/URL 文件名。
    static func preferredDownloadFilename(
        resource: InvoiceResource,
        suggested: String? = nil,
        url: URL? = nil,
        fileExtension: String
    ) -> String {
        let sourceURL = url ?? resource.url
        let displayName = trimmedFilename(resource.name)
        let fallback = displayName.isEmpty ? "invoice-\(resource.uid)" : displayName

        if resource.kind.isAttachment {
            return ensureExtension(sanitize(fallback), fileExtension)
        }

        let chosen = [trimmedFilename(suggested), filenameFromURL(sourceURL)]
            .compactMap { $0 }
            .first(where: isOriginalFilename)
            ?? filenameFromURL(sourceURL)
            ?? (isOriginalFilename(fallback) ? fallback : nil)
            ?? fallback
        return ensureExtension(sanitize(chosen), fileExtension)
    }

    private static func trimmedFilename(_ name: String?) -> String {
        name?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
    }

    private static func filenameFromURL(_ url: URL?) -> String? {
        guard let url else { return nil }
        let name = url.lastPathComponent
        return isOriginalFilename(name) ? name : nil
    }

    private static func isOriginalFilename(_ name: String) -> Bool {
        let cleaned = name.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        guard !cleaned.isEmpty else { return false }
        let file = URL(fileURLWithPath: cleaned)
        let ext = file.pathExtension.lowercased()
        let stem = file.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, !isGenericFilename(stem) else { return false }
        if ["pdf", "ofd", "zip"].contains(ext) { return true }
        return stem.filter(\.isNumber).count >= 8
    }

    private static func isGenericFilename(_ stem: String) -> Bool {
        let generic: Set<String> = [
            "发票pdf文件下载", "下载发票", "点击查看发票", "点击查看ofd发票",
            "点击立即获取", "发票链接", "查看发票", "ofd发票下载", "发票pdf下载"
        ]
        return generic.contains(stem.lowercased())
    }

    private static func ensureExtension(_ filename: String, _ fileExtension: String) -> String {
        guard !fileExtension.isEmpty else { return filename }
        if filename.lowercased().hasSuffix(".\(fileExtension.lowercased())") {
            return filename
        }
        return "\(filename).\(fileExtension)"
    }

    private static func sanitize(_ filename: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let clean = filename
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let limited = String(clean.prefix(120))
        if limited.isEmpty || limited == ".." || limited == "." {
            return "invoice.pdf"
        }
        return limited
    }

    private static func uniqueFilename(base: String, in folder: URL) -> String {
        let url = URL(fileURLWithPath: base)
        let name = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var candidate = base
        var index = 2

        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(name)-\(index)" : "\(name)-\(index).\(ext)"
            index += 1
        }
        return candidate
    }

    /// 微信小程序短链没有文件。`https://wxmpurl.cn/票据` 对应 `weixin://dl/business/?t=票据`。
    public static func weChatMiniProgramURL(for url: URL?) -> URL? {
        guard let url, let host = url.host?.lowercased(),
              host == "wxmpurl.cn" || host == "wxaurl.cn" else { return nil }
        let ticket = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !ticket.isEmpty,
              ticket.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              let scheme = URL(string: "weixin://dl/business/?t=\(ticket)") else { return nil }
        return scheme
    }

    /// 网页入口先请求一次。返回 PDF/OFD/ZIP 就用这份内容；返回网页则只再跟一个文件链接。
    static func resolvedWebEntry(
        from url: URL,
        fetch: (URL) async throws -> RemoteFetch
    ) async throws -> RemoteFetch {
        let first = try await fetch(url)
        if isDirectFile(first.data) { return first }
        guard let next = directFileURL(inHTML: htmlText(first.data), baseURL: first.url),
              next.absoluteString != first.url.absoluteString else {
            throw DownloadError.webEntryNeedsBrowser
        }
        let second = try await fetch(next)
        guard isDirectFile(second.data) else { throw DownloadError.webEntryNeedsBrowser }
        return second
    }

    /// 在网页里找 pdf/ofd/zip。同一页有多种格式时优先 PDF。
    static func directFileURL(inHTML html: String, baseURL: URL) -> URL? {
        let decoded = LinkExtractor.decodeHTMLEntities(html)
        guard let regex = try? NSRegularExpression(
            pattern: #"(?i)href\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#
        ) else { return nil }
        let range = NSRange(decoded.startIndex..<decoded.endIndex, in: decoded)
        var best: (rank: Int, url: URL)?
        for match in regex.matches(in: decoded, range: range) {
            guard let raw = firstCapture(in: decoded, match: match, indexes: [1, 2, 3]),
                  let absolute = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  let scheme = absolute.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let rank = fileRank(of: absolute) else { continue }
            if let best, best.rank <= rank { continue }
            best = (rank, absolute)
        }
        return best?.url
    }

    /// 拉取直链 PDF 供金额展示和后续落盘复用，避免单次链接被请求两遍。
    public static func preview(for resource: InvoiceResource) async -> (amount: String?, data: Data)? {
        guard resource.kind == .invoiceLink, let url = resource.url else { return nil }
        let resolved = (try? await resolvedFileURL(from: secureURL(url))) ?? nil
        let fileURL = secureURL(resolved ?? url)

        var request = URLRequest(url: fileURL)
        request.setValue("Mozilla/5.0 AppleWebKit/605.1.15 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("application/pdf, application/ofd, application/octet-stream, */*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        guard (try? validateDownloadedPayload(data, kind: .invoiceLink, filename: fileURL.lastPathComponent)) != nil else { return nil }
        let amount = data.starts(with: Data("%PDF-".utf8))
            ? InvoiceClassifier.amount(from: MailAttachment(filename: fileURL.lastPathComponent, mimeType: "application/pdf", data: data))
            : nil
        return (amount, data)
    }

    static func validateDownloadedPayload(_ data: Data, kind: InvoiceResourceKind, filename: String? = nil) throws {
        let isPDF = data.starts(with: Data("%PDF-".utf8))
        let isOFD = filename?.lowercased().hasSuffix(".ofd") == true && isZIP(data)
        switch kind {
        case .invoiceLink:
            guard isPDF || isOFD else { throw DownloadError.notDirectPDFLink }
        case .pdfAttachment:
            guard isPDF else { throw DownloadError.notDirectPDFLink }
        case .archiveLink, .fileAttachment:
            guard isPDF || isZIP(data) else { throw DownloadError.notDirectFileLink }
        case .webEntry:
            throw DownloadError.webEntryNeedsBrowser
        }
    }

    private static func fetchViaURLSession(_ url: URL) async throws -> RemoteFetch {
        let requestURL = secureURL(url)
        var request = URLRequest(url: requestURL)
        request.setValue("Mozilla/5.0 AppleWebKit/605.1.15 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue(
            "text/html,application/pdf,application/ofd,application/zip,application/octet-stream,*/*",
            forHTTPHeaderField: "Accept"
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        return RemoteFetch(
            data: data,
            url: response.url ?? requestURL,
            suggestedFilename: repairLatin1Mojibake(response.suggestedFilename)
        )
    }

    private static func writeDownloaded(
        _ payload: Data,
        resource: InvoiceResource,
        suggested: String?,
        sourceURL: URL,
        folder: URL
    ) throws -> URL {
        let isPDF = payload.starts(with: Data("%PDF-".utf8))
        let isArchive = isZIP(payload)
        let isOFDLink = sourceURL.pathExtension.lowercased() == "ofd"
        let fileExtension: String
        if isPDF {
            fileExtension = "pdf"
        } else if isArchive, isOFDLink {
            fileExtension = "ofd"
        } else if isArchive {
            fileExtension = "zip"
        } else {
            fileExtension = sourceURL.pathExtension.isEmpty ? "pdf" : sourceURL.pathExtension
        }
        let filename = uniqueFilename(
            base: preferredDownloadFilename(
                resource: resource,
                suggested: suggested,
                url: sourceURL,
                fileExtension: fileExtension
            ),
            in: folder
        )
        let target = folder.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try payload.write(to: target, options: .atomic)
        return target
    }

    private static func validationKind(for data: Data, url: URL) -> InvoiceResourceKind {
        if data.starts(with: Data("%PDF-".utf8)) { return .invoiceLink }
        if isZIP(data), url.pathExtension.lowercased() == "ofd" { return .invoiceLink }
        return .archiveLink
    }

    private static func isDirectFile(_ data: Data) -> Bool {
        data.starts(with: Data("%PDF-".utf8)) || isZIP(data)
    }

    private static func htmlText(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        return String(data: data, encoding: gb18030) ?? ""
    }

    private static func fileRank(of url: URL) -> Int? {
        let path = url.path.lowercased()
        let query = url.query?.lowercased() ?? ""
        if path.hasSuffix(".pdf") || query.contains(".pdf") { return 0 }
        if path.hasSuffix(".ofd") || query.contains(".ofd") { return 1 }
        if path.hasSuffix(".zip") || query.contains(".zip") { return 2 }
        return nil
    }

    private static func firstCapture(in text: String, match: NSTextCheckingResult, indexes: [Int]) -> String? {
        for index in indexes {
            let range = match.range(at: index)
            guard range.location != NSNotFound, let textRange = Range(range, in: text) else { continue }
            return String(text[textRange])
        }
        return nil
    }

    private static func isZIP(_ data: Data) -> Bool {
        let signatures = [Data([0x50, 0x4B, 0x03, 0x04]), Data([0x50, 0x4B, 0x05, 0x06]), Data([0x50, 0x4B, 0x07, 0x08])]
        return signatures.contains(where: data.starts)
    }

    /// macOS 会拦 http:// 下载。多数开票平台早已支持 https，换过去就能下，也不用放开系统的安全限制。
    static func secureURL(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url ?? url
    }

    private static func resolvedFileURL(from url: URL) async throws -> URL? {
        guard isNuoNuoInvoiceURL(url) else { return nil }
        var openRequest = URLRequest(url: url)
        openRequest.setValue("Mozilla/5.0 AppleWebKit/605.1.15 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let (_, openResponse) = try await URLSession.shared.data(for: openRequest)
        let printURL = openResponse.url ?? url

        guard var detailRequest = nuoNuoInvoiceDetailRequest(from: printURL) else { return nil }
        detailRequest.setValue("Mozilla/5.0 AppleWebKit/605.1.15 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        detailRequest.setValue("https://nnfp.jss.com.cn", forHTTPHeaderField: "Origin")
        detailRequest.setValue(printURL.absoluteString, forHTTPHeaderField: "Referer")
        let (data, _) = try await URLSession.shared.data(for: detailRequest)
        return nuoNuoPDFURL(fromDetailData: data)
    }

    private static func isNuoNuoInvoiceURL(_ url: URL) -> Bool {
        url.host?.lowercased() == "nnfp.jss.com.cn"
    }

    static func nuoNuoInvoiceDetailRequest(from printURL: URL) -> URLRequest? {
        guard let components = URLComponents(url: printURL, resolvingAgainstBaseURL: false),
              let paramList = components.queryItems?.first(where: { $0.name == "paramList" })?.value,
              let endpoint = URL(string: "https://nnfp.jss.com.cn/scan2/getIvcDetailShow.do") else {
            return nil
        }

        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "paramList", value: paramList),
            URLQueryItem(name: "code", value: components.queryItems?.first(where: { $0.name == "code" })?.value),
            URLQueryItem(name: "aliView", value: components.queryItems?.first(where: { $0.name == "aliView" })?.value),
            URLQueryItem(name: "invoiceDetailMiddleUri", value: "/scan-invoice/printQrcode"),
            URLQueryItem(name: "shortLinkSource", value: components.queryItems?.first(where: { $0.name == "shortLinkSource" })?.value ?? "")
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.percentEncodedQuery?.data(using: .utf8)
        return request
    }

    static func nuoNuoPDFURL(fromDetailData data: Data) -> URL? {
        guard let response = try? JSONDecoder().decode(NuoNuoInvoiceDetailResponse.self, from: data),
              response.status == "0000",
              let value = response.data?.invoiceSimpleVo?.url else {
            return nil
        }
        return URL(string: value)
    }

    private struct NuoNuoInvoiceDetailResponse: Decodable {
        var status: String
        var data: Detail?

        struct Detail: Decodable {
            var invoiceSimpleVo: Invoice?
        }

        struct Invoice: Decodable {
            var url: String?
        }
    }
}

public enum DownloadError: LocalizedError, Equatable {
    case missingAttachmentData
    case missingURL
    case notDirectPDFLink
    case notDirectFileLink
    case webEntryNeedsBrowser
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .missingAttachmentData:
            // 缓存恢复的附件行没有文件内容，扫描完成后会自动补上。
            return "附件内容还没加载，请等扫描完成后再下载"
        case .missingURL:
            return "发票链接为空"
        case .notDirectPDFLink:
            return "链接没有直接返回 PDF/OFD，可先在浏览器打开"
        case .notDirectFileLink:
            return "链接没有直接返回 PDF/ZIP 文件，可先在浏览器打开"
        case .webEntryNeedsBrowser:
            return "这是网页入口，请点打开查看"
        case .httpStatus(let status):
            return "下载失败，服务器返回 HTTP \(status)"
        }
    }
}

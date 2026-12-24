import Foundation

public enum MIMEParser {
    public static func parse(uid: Int, data: Data, receivedAt: Date? = nil) -> ParsedMail {
        // Latin-1 一个字节对一个字符，拆信时原样保住字节；等知道每段的 charset 再转成文字。
        let raw = String(data: data, encoding: .isoLatin1) ?? ""
        let (headers, body) = splitHeadersAndBody(raw)
        let parsedHeaders = parseHeaders(headers)
        var collector = PartCollector()
        parsePart(headers: parsedHeaders, body: body, collector: &collector)

        let fallbackText = decodePartBody(body, transferEncoding: parsedHeaders["content-transfer-encoding"])
        let bodyText = collector.bodyText.isEmpty ? fallbackText : collector.bodyText
        let links = LinkExtractor.extract(from: [bodyText, collector.bodyHTML].joined(separator: "\n"))
        let date = parsedHeaders["date"] ?? ""

        return ParsedMail(
            uid: uid,
            subject: decodeHeader(parsedHeaders["subject"] ?? ""),
            from: decodeHeader(parsedHeaders["from"] ?? ""),
            date: date,
            receivedAt: receivedAt ?? MailDateParser.parseHeaderDate(date),
            bodyText: bodyText,
            attachments: collector.attachments,
            links: links
        )
    }

    private struct PartCollector {
        var bodyText = ""
        var bodyHTML = ""
        var attachments: [MailAttachment] = []
    }

    private static func parsePart(headers: [String: String], body: String, collector: inout PartCollector) {
        let contentType = parseContentHeader(headers["content-type"] ?? "text/plain")
        if contentType.value.lowercased().hasPrefix("multipart/"),
           let boundary = contentType.parameters["boundary"] {
            for part in splitMultipartBody(body, boundary: boundary) {
                let (partHeaders, partBody) = splitHeadersAndBody(part)
                parsePart(headers: parseHeaders(partHeaders), body: partBody, collector: &collector)
            }
            return
        }

        let disposition = parseContentHeader(headers["content-disposition"] ?? "")
        let filename = filenameParameter("filename", in: disposition.parameters)
            ?? filenameParameter("name", in: contentType.parameters)
        let mediaType = contentType.value.lowercased()
        let transferEncoding = headers["content-transfer-encoding"]
        let decodedData = decodePartData(body, transferEncoding: transferEncoding)

        if filename != nil || mediaType == "application/pdf" || disposition.value.lowercased() == "attachment" {
            let name = filename ?? unnamedAttachmentName(mediaType: mediaType, data: decodedData)
            collector.attachments.append(MailAttachment(filename: name, mimeType: mediaType, data: decodedData))
            return
        }

        if mediaType.hasPrefix("text/html") {
            let text = string(from: decodedData, charset: contentType.parameters["charset"])
            collector.bodyHTML += "\n" + text
            collector.bodyText += "\n" + stripHTML(text)
        } else if mediaType.hasPrefix("text/") {
            collector.bodyText += "\n" + string(from: decodedData, charset: contentType.parameters["charset"])
        }
    }

    private static func splitHeadersAndBody(_ raw: String) -> (String, String) {
        if let range = raw.range(of: "\r\n\r\n") {
            return (String(raw[..<range.lowerBound]), String(raw[range.upperBound...]))
        }
        if let range = raw.range(of: "\n\n") {
            return (String(raw[..<range.lowerBound]), String(raw[range.upperBound...]))
        }
        return (raw, "")
    }

    private static func parseHeaders(_ raw: String) -> [String: String] {
        let text = string(from: bytes(of: raw), charset: nil)
        var lines: [String] = []
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if let last = lines.indices.last, line.first == " " || line.first == "\t" {
                lines[last] += " " + line.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                lines.append(line)
            }
        }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            headers[String(key)] = value
        }
        return headers
    }

    private static func parseContentHeader(_ value: String) -> (value: String, parameters: [String: String]) {
        let pieces = splitSemicolonHeader(value)
        let main = pieces.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var parameters: [String: String] = [:]

        for piece in pieces.dropFirst() {
            guard let equals = piece.firstIndex(of: "=") else { continue }
            let key = piece[..<equals].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var val = piece[piece.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if val.hasPrefix("\""), val.hasSuffix("\"") {
                val.removeFirst()
                val.removeLast()
            }
            parameters[String(key)] = String(val)
        }
        return (main, parameters)
    }

    private static func splitSemicolonHeader(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false

        for character in value {
            if character == "\"" {
                inQuotes.toggle()
            }
            if character == ";", !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        result.append(current)
        return result
    }

    private static func splitMultipartBody(_ body: String, boundary: String) -> [String] {
        body.components(separatedBy: "--\(boundary)")
            .dropFirst()
            .compactMap { part in
                let trimmed = part.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                guard !trimmed.hasPrefix("--"), !trimmed.isEmpty else { return nil }
                return trimmed
            }
    }

    /// 取附件名，兼容 RFC 2231 的 `filename*=` 和长名字拆成的 `filename*0*=`、`filename*1*=`…
    private static func filenameParameter(_ name: String, in parameters: [String: String]) -> String? {
        var segments: [(value: String, isEncoded: Bool)] = []
        if let whole = parameters["\(name)*"] {
            segments = [(whole, true)]
        } else {
            while true {
                let key = "\(name)*\(segments.count)"
                if let encoded = parameters["\(key)*"] {
                    segments.append((encoded, true))
                } else if let plain = parameters[key] {
                    segments.append((plain, false))
                } else {
                    break
                }
            }
        }
        if segments.isEmpty, let value = parameters[name] {
            segments = [(value, value.contains("''"))]
        }

        var charset: String?
        var data = Data()
        for (index, segment) in segments.enumerated() {
            guard segment.isEncoded else {
                data.append(Data(segment.value.utf8))
                continue
            }
            var value = segment.value
            let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
            if index == 0, pieces.count == 3 {
                charset = String(pieces[0])
                value = String(pieces[2])
            }
            // 百分号编码和 quoted-printable 只差一个引导字符。
            let quoted = value.replacingOccurrences(of: "=", with: "=3D").replacingOccurrences(of: "%", with: "=")
            data.append(decodeQuotedPrintable(Data(quoted.utf8)))
        }
        return data.isEmpty ? nil : decodeHeader(string(from: data, charset: charset))
    }

    /// 没写名字的附件：确实是 PDF/OFD/ZIP 才给对应后缀，别把 XML、图片都冒充成 PDF 发票。
    private static func unnamedAttachmentName(mediaType: String, data: Data) -> String {
        let isPDF = mediaType.contains("pdf") || data.starts(with: Data("%PDF-".utf8))
        let fileExtension = isPDF ? "pdf" : ["ofd", "zip"].first(where: mediaType.contains)
        return "mail-\(UUID().uuidString)" + (fileExtension.map { ".\($0)" } ?? "")
    }

    private static func decodePartBody(_ body: String, transferEncoding: String?) -> String {
        string(from: decodePartData(body, transferEncoding: transferEncoding), charset: nil)
    }

    private static func decodePartData(_ body: String, transferEncoding: String?) -> Data {
        switch transferEncoding?.lowercased() {
        case "base64":
            let cleaned = body.filter { !$0.isWhitespace }
            return Data(base64Encoded: String(cleaned)) ?? Data()
        case "quoted-printable":
            return decodeQuotedPrintable(bytes(of: body))
        default:
            return bytes(of: body)
        }
    }

    /// `parse` 按 Latin-1 读进来的文本还原成原始字节。
    private static func bytes(of raw: String) -> Data {
        raw.data(using: .isoLatin1) ?? Data(raw.utf8)
    }

    private static func decodeQuotedPrintable(_ data: Data) -> Data {
        let bytes = Array(data)
        var output = Data()
        var index = 0

        while index < bytes.count {
            if bytes[index] == 61, index + 1 < bytes.count {
                if bytes[index + 1] == 10 {
                    index += 2
                    continue
                }
                if index + 2 < bytes.count, bytes[index + 1] == 13, bytes[index + 2] == 10 {
                    index += 3
                    continue
                }
                if index + 2 < bytes.count,
                   let value = UInt8(String(bytes: bytes[(index + 1)...(index + 2)], encoding: .ascii) ?? "", radix: 16) {
                    output.append(value)
                    index += 3
                    continue
                }
            }
            output.append(bytes[index])
            index += 1
        }
        return output
    }

    static func decodeHeader(_ value: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#) else {
            return value
        }
        let nsRange = NSRange(value.startIndex..<value.endIndex, in: value)
        let matches = regex.matches(in: value, range: nsRange)
        guard !matches.isEmpty else { return value }

        var result = ""
        var cursor = value.startIndex
        // 相邻的编码块先拼字节再解码：有的邮件把一个汉字从中间切开，中间的空白按规范也不算内容。
        var pending: (charset: String, data: Data)?
        func flush() {
            if let pending { result += string(from: pending.data, charset: pending.charset) }
            pending = nil
        }

        for match in matches {
            guard let fullRange = Range(match.range(at: 0), in: value),
                  let charsetRange = Range(match.range(at: 1), in: value),
                  let encodingRange = Range(match.range(at: 2), in: value),
                  let payloadRange = Range(match.range(at: 3), in: value) else {
                continue
            }

            let gap = value[cursor..<fullRange.lowerBound]
            if pending == nil || !gap.allSatisfy(\.isWhitespace) {
                flush()
                result += gap
            }
            let charset = String(value[charsetRange]).lowercased()
            let encoding = String(value[encodingRange]).lowercased()
            let payload = String(value[payloadRange])
            let data: Data?
            if encoding == "b" {
                data = Data(base64Encoded: payload)
            } else {
                data = decodeQuotedPrintable(Data(payload.replacingOccurrences(of: "_", with: " ").utf8))
            }
            if let data {
                if pending?.charset != charset {
                    flush()
                    pending = (charset, Data())
                }
                pending?.data.append(data)
            } else {
                flush()
                result += value[fullRange]
            }
            cursor = fullRange.upperBound
        }
        flush()
        result += String(value[cursor...])
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func string(from data: Data, charset: String?) -> String {
        if let charset, !charset.isEmpty {
            // 标着 gb2312/gbk 的邮件常含"喆""玥"这类超集字，统一按 GB18030 解。
            let isChinese = charset.lowercased().hasPrefix("gb")
            let cfEncoding = isChinese ? gb18030 : CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
                if let value = String(data: data, encoding: String.Encoding(rawValue: nsEncoding)) {
                    return value
                }
            }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gb18030)))
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    private static let gb18030 = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)

    private static func stripHTML(_ html: String) -> String {
        let withoutScripts = html.replacingOccurrences(
            of: #"(?is)<(script|style)[^>]*>.*?</\1>"#,
            with: " ",
            options: .regularExpression
        )
        let withoutTags = withoutScripts.replacingOccurrences(
            of: #"(?s)<[^>]+>"#,
            with: " ",
            options: .regularExpression
        )
        return LinkExtractor.decodeHTMLEntities(withoutTags)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

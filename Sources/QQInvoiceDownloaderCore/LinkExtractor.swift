import Foundation

public enum LinkExtractor {
    public static func extract(from text: String) -> [MailLink] {
        let decoded = decodeHTMLEntities(text)
        var seen = Set<String>()
        var links: [MailLink] = []

        for candidate in anchors(in: decoded) + hrefs(in: decoded).map({ LinkCandidate(url: $0) }) + bareURLs(in: decoded).map({ LinkCandidate(url: $0) }) {
            let trimmed = trimURL(candidate.url)
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  seen.insert(url.absoluteString).inserted else {
                continue
            }
            links.append(MailLink(url: url, label: candidate.label, contextHint: candidate.contextHint))
        }
        return links
    }

    private struct LinkCandidate {
        var url: String
        var label: String = ""
        var contextHint: String = ""
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")

        if let regex = try? NSRegularExpression(pattern: #"&#x([0-9a-fA-F]+);|&#([0-9]+);"#) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..<result.endIndex, in: result)).reversed()
            for match in matches {
                guard let full = Range(match.range(at: 0), in: result) else { continue }
                let hexRange = Range(match.range(at: 1), in: result)
                let decimalRange = Range(match.range(at: 2), in: result)
                let scalarValue: UInt32?
                if let hexRange {
                    scalarValue = UInt32(String(result[hexRange]), radix: 16)
                } else if let decimalRange {
                    scalarValue = UInt32(String(result[decimalRange]), radix: 10)
                } else {
                    scalarValue = nil
                }
                if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                    result.replaceSubrange(full, with: String(Character(scalar)))
                }
            }
        }
        return result
    }

    private static func anchors(in text: String) -> [LinkCandidate] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?is)<a\b[^>]*href\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))[^>]*>(.*?)</a>"#
        ) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            let value = firstCapture(in: text, match: match, indexes: [1, 2, 3])
            guard let value else { return nil }
            let label = firstCapture(in: text, match: match, indexes: [4]).map(plainText) ?? ""
            let contextHint = precedingBracketContext(in: text, before: match.range) ?? ""
            return LinkCandidate(url: value, label: label, contextHint: contextHint)
        }
    }

    // 有些邮件把格式标签写在链接前面的纯文本里（如"【PDF格式文件】→ <a>点击获取</a>"），
    // 不在 <a> 标签内，锚文本本身分不出格式，只能靠邻近的方括号文本兜底当显示名。
    private static func precedingBracketContext(in text: String, before matchRange: NSRange) -> String? {
        guard let matchStart = Range(matchRange, in: text)?.lowerBound else { return nil }
        let windowStart = text.index(matchStart, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let window = String(text[windowStart..<matchStart])
        guard let regex = try? NSRegularExpression(pattern: #"【([^【】]{1,20})】\s*(?:→|:|：)?\s*$"#) else {
            return nil
        }
        let range = NSRange(window.startIndex..<window.endIndex, in: window)
        guard let match = regex.firstMatch(in: window, range: range),
              let captureRange = Range(match.range(at: 1), in: window) else {
            return nil
        }
        return String(window[captureRange]).trimmingCharacters(in: .whitespaces)
    }

    private static func hrefs(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)href\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            firstCapture(in: text, match: match, indexes: [1, 2, 3])
        }
    }

    private static func bareURLs(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"']+"#, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let valueRange = Range(match.range, in: text) else { return nil }
            return String(text[valueRange])
        }
    }

    private static func trimURL(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: " \n\r\t,.;，。)]}）】>\"'"))
    }

    private static func firstCapture(in text: String, match: NSTextCheckingResult, indexes: [Int]) -> String? {
        for index in indexes {
            guard index < match.numberOfRanges,
                  let range = Range(match.range(at: index), in: text) else {
                continue
            }
            return String(text[range])
        }
        return nil
    }

    private static func plainText(_ html: String) -> String {
        decodeHTMLEntities(
            html.replacingOccurrences(of: #"(?s)<[^>]+>"#, with: " ", options: .regularExpression)
        )
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation

public enum CredentialsLoader {
    public static func load(from path: String) throws -> MailCredentials {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return try parse(text)
    }

    public static func parse(_ text: String) throws -> MailCredentials {
        let emailPattern = #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#
        guard let email = firstMatch(emailPattern, in: text, options: [.caseInsensitive]) else {
            throw CredentialsError.missingEmail
        }

        let normalized = text
            .replacingOccurrences(of: "：", with: ":")
            .components(separatedBy: .newlines)

        let authLine = normalized.first { line in
            line.localizedCaseInsensitiveContains("授权码") && line.contains(":")
        }
        let code = authLine?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let authCode = code, !authCode.isEmpty else {
            throw CredentialsError.missingAuthCode
        }

        return MailCredentials(email: email, authCode: authCode)
    }

    private static func firstMatch(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let matchRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[matchRange])
    }
}

public enum CredentialsError: LocalizedError, Equatable {
    case missingEmail
    case missingAuthCode

    public var errorDescription: String? {
        switch self {
        case .missingEmail:
            return "授权码文件里没有找到邮箱地址"
        case .missingAuthCode:
            return "授权码文件里没有找到授权码"
        }
    }
}

import Foundation

// @unchecked Sendable — safe because each instance is only ever touched by the single
// worker task that owns it; close() may run from cancellation or the idle-timeout watchdog to abort a blocked read.
public final class IMAPClient: @unchecked Sendable {
    private let host: String
    private let port: Int
    private let idleTimeout: TimeInterval
    private let streamLock = NSLock()
    private var input: InputStream?
    private var output: OutputStream?
    private var isClosed = false
    private var buffer = Data()
    private var tagCounter = 0

    public init(host: String = "imap.qq.com", port: Int = 993, idleTimeout: TimeInterval = 60) {
        self.host = host
        self.port = port
        self.idleTimeout = idleTimeout
    }

    public func connect() throws {
        var readStream: InputStream?
        var writeStream: OutputStream?
        Stream.getStreamsToHost(withName: host, port: port, inputStream: &readStream, outputStream: &writeStream)
        guard let readStream, let writeStream else {
            throw IMAPError.connectionFailed("无法创建 IMAP 连接")
        }

        readStream.setProperty(StreamSocketSecurityLevel.negotiatedSSL, forKey: .socketSecurityLevelKey)
        writeStream.setProperty(StreamSocketSecurityLevel.negotiatedSSL, forKey: .socketSecurityLevelKey)
        readStream.open()
        writeStream.open()
        let connected = streamLock.withLock {
            guard !isClosed else { return false }
            input = readStream
            output = writeStream
            return true
        }
        guard connected else {
            readStream.close()
            writeStream.close()
            throw IMAPError.connectionFailed("IMAP 连接已关闭")
        }

        let greeting = try readLine()
        guard greeting.hasPrefix("* OK") else {
            throw IMAPError.connectionFailed(greeting)
        }
    }

    public func login(email: String, authCode: String) throws {
        _ = try command("LOGIN \(quote(email)) \(quote(authCode))")
    }

    public func selectInbox() throws {
        _ = try command("SELECT INBOX")
    }

    public func fetchUIDs(in dateRange: MailDateRange = MailDateRange()) throws -> [Int] {
        let response = try command("UID SEARCH \(dateRange.imapSearchCriteria())")
        return response.lines
            .first(where: { $0.hasPrefix("* SEARCH") })?
            .split(separator: " ")
            .dropFirst(2)
            .compactMap { Int($0) }
            ?? []
    }

    public func fetchMessage(uid: Int) throws -> RawMailMessage {
        let response = try command("UID FETCH \(uid) (INTERNALDATE BODY.PEEK[])")
        guard let literal = response.literals.first else {
            throw IMAPError.badResponse("邮件 \(uid) 没有返回正文")
        }
        return RawMailMessage(uid: uid, data: literal, receivedAt: internalDate(from: response.lines))
    }

    public func fetchRawMessage(uid: Int) throws -> Data {
        try fetchMessage(uid: uid).data
    }

    public func logout() {
        _ = try? command("LOGOUT")
        close()
    }

    public func close() {
        let streams = streamLock.withLock {
            isClosed = true
            let streams = (input, output)
            input = nil
            output = nil
            return streams
        }
        streams.0?.close()
        streams.1?.close()
    }

    private struct IMAPResponse {
        var lines: [String] = []
        var literals: [Data] = []
    }

    private func command(_ text: String) throws -> IMAPResponse {
        tagCounter += 1
        let tag = String(format: "A%04d", tagCounter)
        try write("\(tag) \(text)\r\n")

        var response = IMAPResponse()
        while true {
            let line = try readLine()
            response.lines.append(line)

            if let byteCount = literalByteCount(in: line) {
                response.literals.append(try readBytes(count: byteCount))
            }

            if line.hasPrefix("\(tag) ") {
                guard line.localizedCaseInsensitiveContains(" OK") else {
                    throw IMAPError.commandFailed(line)
                }
                return response
            }
        }
    }

    private func write(_ text: String) throws {
        guard let output = streamLock.withLock({ output }), let data = text.data(using: .utf8) else {
            throw IMAPError.connectionFailed("IMAP 输出流未连接")
        }
        try data.withUnsafeBytes { pointer in
            guard let base = pointer.bindMemory(to: UInt8.self).baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = performWithIdleTimeout {
                    output.write(base.advanced(by: written), maxLength: data.count - written)
                }
                if count <= 0 {
                    throw IMAPError.connectionFailed(output.streamError?.localizedDescription ?? "写入 IMAP 失败")
                }
                written += count
            }
        }
    }

    private func readLine() throws -> String {
        while true {
            if let range = buffer.range(of: Data([13, 10])) {
                let lineData = buffer[..<range.lowerBound]
                buffer.removeSubrange(..<range.upperBound)
                return String(data: lineData, encoding: .utf8)
                    ?? String(data: lineData, encoding: .isoLatin1)
                    ?? ""
            }
            try fillBuffer()
        }
    }

    private func readBytes(count: Int) throws -> Data {
        while buffer.count < count {
            try fillBuffer()
        }
        let data = buffer.prefix(count)
        buffer.removeSubrange(..<buffer.index(buffer.startIndex, offsetBy: count))
        return Data(data)
    }

    private func fillBuffer() throws {
        guard let input = streamLock.withLock({ input }) else {
            throw IMAPError.connectionFailed("IMAP 输入流未连接")
        }
        var temp = [UInt8](repeating: 0, count: 16 * 1024)
        let count = performWithIdleTimeout {
            input.read(&temp, maxLength: temp.count)
        }
        if count > 0 {
            buffer.append(temp, count: count)
            return
        }
        throw IMAPError.connectionFailed(input.streamError?.localizedDescription ?? "IMAP 连接已关闭")
    }

    private func performWithIdleTimeout<T>(_ operation: () -> T) -> T {
        Self.performWithIdleTimeout(seconds: idleTimeout, onTimeout: { [weak self] in
            self?.close()
        }, operation: operation)
    }

    static func performWithIdleTimeout<T>(
        seconds: TimeInterval,
        onTimeout: @escaping @Sendable () -> Void,
        operation: () -> T
    ) -> T {
        let timeout = DispatchWorkItem(block: onTimeout)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timeout)
        defer { timeout.cancel() }
        return operation()
    }

    private func literalByteCount(in line: String) -> Int? {
        guard line.hasSuffix("}"),
              let open = line.lastIndex(of: "{"),
              let count = Int(line[line.index(after: open)..<line.index(before: line.endIndex)]) else {
            return nil
        }
        return count
    }

    private func internalDate(from lines: [String]) -> Date? {
        let joined = lines.joined(separator: "\n")
        guard let regex = try? NSRegularExpression(pattern: #"INTERNALDATE "([^"]+)""#, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(joined.startIndex..<joined.endIndex, in: joined)
        guard let match = regex.firstMatch(in: joined, range: range),
              let dateRange = Range(match.range(at: 1), in: joined) else {
            return nil
        }
        return MailDateParser.parseInternalDate(String(joined[dateRange]))
    }

    private func quote(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
    }
}

public enum IMAPError: LocalizedError, Equatable {
    case connectionFailed(String)
    case commandFailed(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let message), .commandFailed(let message), .badResponse(let message):
            return message
        }
    }

    /// 是账号/授权码不对（要重新登录），而不是网络或服务器问题。
    /// QQ 邮箱的原文形如 `A0002 NO Login fail. Please enter your authorization code to login.`
    public var isAuthenticationFailure: Bool {
        guard case .commandFailed(let message) = self else { return false }
        let lowercased = message.lowercased()
        return ["authenticationfailed", "login fail", "authorization code", "invalid credentials"]
            .contains { lowercased.contains($0) }
    }
}

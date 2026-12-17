import Foundation
import CoreFoundation
import RecorderCore

public struct ReferencePage: Sendable, Equatable {
    public let url: URL
    public let title: String?
    public let text: String?
    /// A reason for the live chat to show. Never part of the page content sent to a model.
    public let failure: PageReadFailure?
    public init(url: URL, title: String? = nil, text: String? = nil, failure: PageReadFailure? = nil) {
        self.url = url; self.title = title; self.text = text
        self.failure = text == nil ? failure : nil
    }
}

public struct ReferenceHTTPResponse: Sendable {
    public let status: Int
    public let contentType: String
    public let finalURL: URL?
    public let body: AsyncThrowingStream<Data, any Error>
    public let cancel: @Sendable () -> Void
    public init(status: Int, contentType: String, finalURL: URL? = nil, body: AsyncThrowingStream<Data, any Error>,
                cancel: @escaping @Sendable () -> Void = {}) {
        self.status = status; self.contentType = contentType; self.finalURL = finalURL; self.body = body; self.cancel = cancel
    }
}

/// What reads the pages behind URLs for a summary or a chat: a plain GET, or Claude Code. Which one is a setting, so
/// both callers ask this and neither names a reader.
public protocol ReferenceReading: Sendable {
    /// One page for each distinct URL, in order of first appearance, at most `ReferenceURLs.limit`. A page that cannot be
    /// read comes back with its URL and a failure reason. Only cancellation throws.
    func fetch(_ urls: [URL]) async throws -> [ReferencePage]
}

/// Both live chat hosts receive one result per input link, in order, including why a page has no text.
enum LiveChatPages {
    static func read(_ urls: [URL], with reader: (any ReferenceReading)?) async throws -> [ChatPage] {
        guard let reader else { return urls.map { ChatPage(url: $0, failure: .disabled) } }
        let read = try await reader.fetch(urls)
        return urls.map { url in
            let page = read.first { $0.url.absoluteString == url.absoluteString }
            return ChatPage(url: url, title: page?.title, text: page?.text, failure: page?.failure)
        }
    }
}

public enum ReferenceURLs {
    public static let limit = 10

    public static func distinct(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return Array(urls.filter { seen.insert($0.absoluteString).inserted }.prefix(limit))
    }
}

public struct ReferenceFetcher: ReferenceReading {
    private let transport: @Sendable (URLRequest) async throws -> ReferenceHTTPResponse
    public init(transport: @escaping @Sendable (URLRequest) async throws -> ReferenceHTTPResponse) { self.transport = transport }
    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false; configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        self.init { request in
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let (body, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            let reader = Task {
                do {
                    var buffer = Data()
                    var count = 0
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        count += 1
                        guard count <= 1_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
                        buffer.append(byte)
                        if buffer.count >= 4096 { continuation.yield(buffer); buffer.removeAll(keepingCapacity: true) }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in reader.cancel() }
            return ReferenceHTTPResponse(status: response.statusCode, contentType: response.value(forHTTPHeaderField: "Content-Type") ?? "",
                                         finalURL: response.url, body: body, cancel: { reader.cancel() })
        }
    }

    public func fetch(_ urls: [URL]) async throws -> [ReferencePage] {
        var pages: [ReferencePage] = []
        for url in ReferenceURLs.distinct(urls) {
            try Task.checkCancellation()
            pages.append(try await fetch(url))
        }
        return pages
    }

    public func fetch(_ url: URL) async throws -> ReferencePage {
        do {
            try Task.checkCancellation()
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return ReferencePage(url: url, failure: .unsupportedFormat)
            }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.httpMethod = "GET"
            let response = try await transport(request)
            defer { response.cancel() }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                switch response.status {
                case 200..<300: break
                case 401: return ReferencePage(url: url, failure: .loginRequired)
                case 403: return ReferencePage(url: url, failure: .accessDenied)
                case 404, 410: return ReferencePage(url: url, failure: .notFound)
                case 408, 504: return ReferencePage(url: url, failure: .timedOut)
                default: return ReferencePage(url: url, failure: .unknown)
                }
                let mime = response.contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
                guard ["text/html", "text/plain"].contains(mime) else { return ReferencePage(url: url, failure: .unsupportedFormat) }
                // A sign-in redirect often ends with HTTP 200. Don't pass that screen off as the requested article.
                if mime == "text/html", let path = response.finalURL?.path.lowercased(), path != url.path.lowercased(),
                   ["/login", "/signin", "/sign-in", "/sign_in", "/users/sign_in"].contains(path) {
                    return ReferencePage(url: url, failure: .loginRequired)
                }
                var data = Data()
                for try await chunk in response.body {
                    try Task.checkCancellation()
                    guard chunk.count <= 1_000_000 - data.count else { return ReferencePage(url: url, failure: .tooLarge) }
                    data.append(chunk)
                }
                try Task.checkCancellation()
                let source = ReferenceHTML.decode(data, contentType: response.contentType)
                if mime == "text/plain" {
                    guard !source.allSatisfy(\.isWhitespace) else { return ReferencePage(url: url, failure: .unknown) }
                    return ReferencePage(url: url, text: ReferenceHTML.capped(source))
                }
                let page = ReferenceHTML.extract(source)
                guard !page.text.isEmpty else { return ReferencePage(url: url, failure: .unknown) }
                return ReferencePage(url: url, title: page.title, text: page.text)
            } onCancel: { response.cancel() }
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            switch (error as? URLError)?.code {
            case .timedOut: return ReferencePage(url: url, failure: .timedOut)
            case .userAuthenticationRequired: return ReferencePage(url: url, failure: .loginRequired)
            case .dataLengthExceedsMaximum: return ReferencePage(url: url, failure: .tooLarge)
            default: return ReferencePage(url: url, failure: .unknown)
            }
        }
    }
}

public enum ReferenceHTML {
    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) }
    private static func replace(_ text: String, _ pattern: String, _ replacement: String) -> String {
        regex(pattern).stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }
    private static func capture(_ text: String, _ pattern: String) -> String? {
        guard let match = regex(pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
    public static func capped(_ text: String) -> String { text.count > 6000 ? String(text.prefix(6000)) + "…" : text }

    public static func decode(_ data: Data, contentType: String) -> String {
        let preview = String(data: data, encoding: .isoLatin1) ?? ""
        let charset = capture(contentType, #"charset\s*=\s*["']?([^\s;"']+)"#)
            ?? capture(preview, #"<meta\b[^>]*charset\s*=\s*["']?([^\s/>"']+)"#)
        if let charset {
            let value = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if value != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))) { return text }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    public static func extract(_ html: String) -> (title: String?, text: String) {
        let clean = replace(html, #"<!--.*?-->"#, "")
        var title = capture(clean, #"<title\b[^>]*>(.*?)</title\s*>"#)
        if title == nil {
            let tags = regex(#"<meta\b[^>]*>"#).matches(in: clean, range: NSRange(clean.startIndex..., in: clean))
            for match in tags {
                let tag = (clean as NSString).substring(with: match.range)
                if capture(tag, #"(?:property|name)\s*=\s*["'](og:title)["']"#) != nil {
                    title = capture(tag, #"content\s*=\s*["'](.*?)["']"#); break
                }
            }
        }
        var body = replace(clean, #"<(script|style|noscript|svg|head|title)\b[^>]*>.*?</\1\s*>"#, "")
        body = replace(body, #"</?(?:p|div|br|li|h[1-6]|tr)\b[^>]*>"#, "\n")
        body = replace(body, #"<[^>]*>"#, "")
        body = entities(body).components(separatedBy: .newlines).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty }.joined(separator: "\n")
        return (title.map { entities(replace($0, "<[^>]*>", "")).split(whereSeparator: \.isWhitespace).joined(separator: " ") }, capped(body))
    }

    private static func entities(_ text: String) -> String {
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
        let matches = regex(#"&(#x[0-9a-f]+|#[0-9]+|amp|lt|gt|quot|apos|nbsp);"#).matches(in: text, range: NSRange(text.startIndex..., in: text))
        var output = text
        for match in matches.reversed() {
            let key = (text as NSString).substring(with: match.range(at: 1)).lowercased()
            let value: String?
            if key.hasPrefix("#") {
                let hex = key.hasPrefix("#x")
                value = UInt32(key.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10).flatMap(Unicode.Scalar.init).map(String.init)
            } else { value = named[key] }
            if let value, let range = Range(match.range, in: output) { output.replaceSubrange(range, with: value) }
        }
        return output
    }
}

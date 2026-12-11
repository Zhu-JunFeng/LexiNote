import Foundation

enum OnlineTranslationProvider: String, Sendable {
    case myMemory = "MyMemory"
    case google = "Google 网页翻译"
    case mixed = "MyMemory · Google 网页翻译"
}

struct OnlineTranslationResult: Sendable {
    let text: String
    let provider: OnlineTranslationProvider
}

enum OnlineTranslationError: LocalizedError {
    case invalidResponse
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "在线翻译未返回有效译文。"
        case .unavailable(let detail): "在线翻译暂不可用：\(detail)"
        }
    }
}

/// A no-key fallback for short text. Google is used only after MyMemory fails.
actor OnlineTranslationService {
    private let session: URLSession
    private var cache: [String: OnlineTranslationResult] = [:]

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            configuration.timeoutIntervalForResource = 12
            self.session = URLSession(configuration: configuration)
        }
    }

    func translate(_ text: String, from source: String, to target: String) async throws -> OnlineTranslationResult {
        let key = "\(source)|\(target)|\(text)"
        if let cached = cache[key] { return cached }
        let parts = Self.pieces(for: text)
        guard parts.contains(where: { !$0.text.isEmpty }) else { throw OnlineTranslationError.invalidResponse }

        var translated = ""
        var providers: Set<OnlineTranslationProvider> = []
        for part in parts {
            if part.text.isEmpty {
                translated += part.separator
                continue
            }
            try Task.checkCancellation()
            let result: OnlineTranslationResult
            do {
                result = try await myMemory(part.text, from: source, to: target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                do {
                    result = try await google(part.text, from: source, to: target)
                } catch {
                    throw OnlineTranslationError.unavailable("MyMemory 未提供译文，Google：\(error.localizedDescription)")
                }
            }
            providers.insert(result.provider)
            translated += result.text + part.separator
        }
        let provider: OnlineTranslationProvider = providers.count > 1 ? .mixed : (providers.first ?? .myMemory)
        let result = OnlineTranslationResult(text: translated, provider: provider)
        cache[key] = result
        return result
    }

    /// Keep every MyMemory request below its documented 500 UTF-8 byte limit.
    /// Paragraphs are sent separately; long paragraphs break at punctuation or spaces.
    static func segments(for text: String) -> [String] {
        pieces(for: text).map(\.text).filter { !$0.isEmpty }
    }

    private struct Piece {
        let text: String
        let separator: String
    }

    private static func pieces(for text: String) -> [Piece] {
        let limit = 500
        var result: [Piece] = []
        let paragraphs = text.components(separatedBy: "\n")
        for (index, paragraph) in paragraphs.enumerated() {
            let lineBreak = index < paragraphs.count - 1 ? "\n" : ""
            var remaining = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if remaining.isEmpty {
                result.append(Piece(text: "", separator: lineBreak))
                continue
            }
            while !remaining.isEmpty {
                if remaining.utf8.count <= limit {
                    result.append(Piece(text: remaining, separator: lineBreak))
                    break
                }
                var byteCount = 0
                var boundary = remaining.startIndex
                var preferred: String.Index?
                for character in remaining {
                    let size = String(character).utf8.count
                    if byteCount + size > limit { break }
                    byteCount += size
                    boundary = remaining.index(after: boundary)
                    if character.isWhitespace || ".!?。！？；;".contains(character) {
                        preferred = boundary
                    }
                }
                let end = preferred ?? boundary
                guard end > remaining.startIndex else { break }
                let prefix = String(remaining[..<end])
                remaining = String(remaining[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let separator = remaining.isEmpty ? lineBreak : (prefix.last?.isWhitespace == true ? " " : "")
                result.append(Piece(text: prefix.trimmingCharacters(in: .whitespacesAndNewlines),
                                    separator: separator))
            }
        }
        return result
    }

    private func myMemory(_ text: String, from source: String, to target: String) async throws -> OnlineTranslationResult {
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")!
        components.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(apiCode(source))|\(apiCode(target))")
        ]
        let (data, response) = try await session.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let payload = try? JSONDecoder().decode(MyMemoryResponse.self, from: data),
              payload.responseStatus == 200,
              payload.quotaFinished != true,
              let translation = payload.responseData?.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !translation.isEmpty,
              translation.caseInsensitiveCompare(text) != .orderedSame else {
            throw OnlineTranslationError.invalidResponse
        }
        return OnlineTranslationResult(text: translation, provider: .myMemory)
    }

    private func google(_ text: String, from source: String, to target: String) async throws -> OnlineTranslationResult {
        // This is an undocumented web endpoint. Do not retry or work around rate limits.
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: apiCode(source)),
            URLQueryItem(name: "tl", value: apiCode(target)),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text)
        ]
        let (data, response) = try await session.data(from: components.url!)
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw OnlineTranslationError.invalidResponse
        }
        guard status == 200 else {
            throw OnlineTranslationError.unavailable(status == 429 ? "Google 已限制请求（429）。" : "Google 返回 HTTP \(status)。")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let sentences = root.first as? [Any] else {
            throw OnlineTranslationError.invalidResponse
        }
        let value = sentences.compactMap { item -> String? in
            guard let fields = item as? [Any] else { return nil }
            return fields.first as? String
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.caseInsensitiveCompare(text) != .orderedSame else {
            throw OnlineTranslationError.invalidResponse
        }
        return OnlineTranslationResult(text: value, provider: .google)
    }

    private func apiCode(_ code: String) -> String {
        code == "zh" ? "zh-CN" : code
    }
}

private struct MyMemoryResponse: Decodable {
    struct Data: Decodable { let translatedText: String? }
    let responseData: Data?
    let responseStatus: Int?
    let quotaFinished: Bool?
}

import SwiftData
import XCTest
@testable import LexiNote

final class DictionaryAndBackupTests: XCTestCase {
    func testBilingualDirectionDetectsChineseAndEnglishSentences() {
        XCTAssertEqual(BilingualDirection.source(for: "我今天读了一本书。"), "zh")
        XCTAssertEqual(BilingualDirection.source(for: "I read a book today."), "en")
        XCTAssertEqual(BilingualDirection.target(for: "zh"), "en")
        XCTAssertEqual(BilingualDirection.target(for: "en"), "zh")
        XCTAssertNil(BilingualDirection.source(for: "123!?"))
    }

    func testOnlineTranslationFallsBackToGoogleWhenMyMemoryHasNoTranslation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubTranslationURLProtocol.self]
        let service = OnlineTranslationService(session: URLSession(configuration: configuration))
        let result = try await service.translate("I read a book.", from: "en", to: "zh")
        XCTAssertEqual(result.text, "我读了一本书。")
        XCTAssertEqual(result.provider, .google)
    }

    func testOnlineTranslationUsesMyMemoryAndReportsGoogleRateLimit() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubTranslationURLProtocol.self]
        let service = OnlineTranslationService(session: URLSession(configuration: configuration))
        let result = try await service.translate("Hello", from: "en", to: "zh")
        XCTAssertEqual(result.text, "你好")
        XCTAssertEqual(result.provider, .myMemory)

        do {
            _ = try await service.translate("Rate limit", from: "en", to: "zh")
            XCTFail("Expected the Google rate limit to be shown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("429"))
        }
    }

    func testOnlineTranslationChunksChineseByUTF8Bytes() {
        let chunks = OnlineTranslationService.segments(for: String(repeating: "中文句子。", count: 90))
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.utf8.count <= 500 })
        XCTAssertEqual(chunks.joined(), String(repeating: "中文句子。", count: 90))
    }

    func testBundledCantoneseDictionaryFindsColloquialTerm() async {
        let entry = await DialectDictionaryService().lookup("唔該", dialect: .cantonese)
        XCTAssertEqual(entry?.term, "唔該")
        XCTAssertEqual(entry?.pronunciation, "m4 goi1")
        XCTAssertTrue(entry?.definitions.contains(where: { $0.contains("thanks") }) == true)
    }

    func testHokkienDictionaryReadsPronunciationAndMeaning() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubHokkienURLProtocol.self]
        let service = DialectDictionaryService(session: URLSession(configuration: configuration))
        let entry = await service.lookup("食", dialect: .taiwaneseHokkien)
        XCTAssertEqual(entry?.pronunciation, "tsia̍h")
        XCTAssertEqual(entry?.definitions.first, "吃。")
        XCTAssertEqual(entry?.sourceURL.host, "www.moedict.tw")
    }

    func testBundledDictionaryReturnsChineseAndEnglishOffline() async {
        let service = DictionaryService()
        let entry = await service.localEntry(term: "apple")
        XCTAssertEqual(entry.term.lowercased(), "apple")
        XCTAssertFalse(entry.chineseDefinitions.isEmpty)
        XCTAssertFalse(entry.englishSenses.isEmpty)
    }

    func testKnownInflectionsResolveToDictionaryHeadwords() async {
        let service = DictionaryService()
        let running = await service.preferredTerm(for: "running")
        let went = await service.preferredTerm(for: "went")
        let phrase = await service.preferredTerm(for: "take off")
        let inflectedPhrase = await service.preferredTerm(for: "running shoes")
        XCTAssertEqual(running, "run")
        XCTAssertEqual(went, "go")
        XCTAssertEqual(phrase, "take off")
        XCTAssertEqual(inflectedPhrase, "running shoes")
    }

    func testOnlineFallbackSuppliesExampleWhenPrimaryFails() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubDictionaryURLProtocol.self]
        let service = DictionaryService(session: URLSession(configuration: configuration))
        let entry = await service.lookup(term: "context")
        XCTAssertTrue(entry.wasFetchedOnline)
        XCTAssertEqual(entry.onlineSource, "EnglishDictionaryAPI · Wiktionary")
        XCTAssertEqual(entry.englishSenses.first?.example, "Learn words in context.")
        XCTAssertFalse(entry.chineseDefinitions.isEmpty)
    }

    @MainActor
    func testBackupRoundTripPreservesReviewProgressAndSkipsDuplicates() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let original = try ModelContainer(for: VocabWord.self, configurations: configuration)
        let sourceContext = original.mainContext
        let word = VocabWord(term: "context", chineseMeaning: "语境", englishMeaning: "surrounding words",
                             example: "Learn words in context.", note: "work reading", reviewStage: 2, reviewCount: 5)
        sourceContext.insert(word)
        try sourceContext.save()

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LexiNote-backup-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try BackupService().exportWords(sourceContext, to: url)

        let restored = try ModelContainer(for: VocabWord.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let targetContext = restored.mainContext
        let first = try BackupService().importWords(from: url, into: targetContext)
        XCTAssertEqual(first.imported, 1)
        let second = try BackupService().importWords(from: url, into: targetContext)
        XCTAssertEqual(second.skipped, 1)
        let words = try targetContext.fetch(FetchDescriptor<VocabWord>())
        XCTAssertEqual(words.count, 1)
        XCTAssertEqual(words.first?.chineseMeaning, "语境")
        XCTAssertEqual(words.first?.example, "Learn words in context.")
        XCTAssertEqual(words.first?.reviewStage, 2)
        XCTAssertEqual(words.first?.reviewCount, 5)
        XCTAssertEqual(words.first!.nextReviewAt.timeIntervalSince1970,
                       word.nextReviewAt.timeIntervalSince1970, accuracy: 0.001)
    }

    @MainActor
    func testWordPersistsAfterReopeningStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LexiNote-store-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("words.store")

        do {
            let container = try ModelContainer(for: VocabWord.self,
                                               configurations: ModelConfiguration(url: storeURL))
            let context = container.mainContext
            context.insert(VocabWord(term: "resilience", chineseMeaning: "韧性",
                                     example: "She showed resilience."))
            try context.save()
        }

        let reopened = try ModelContainer(for: VocabWord.self,
                                          configurations: ModelConfiguration(url: storeURL))
        let words = try reopened.mainContext.fetch(FetchDescriptor<VocabWord>())
        XCTAssertEqual(words.count, 1)
        XCTAssertEqual(words.first?.chineseMeaning, "韧性")
        XCTAssertEqual(words.first?.example, "She showed resilience.")
    }
}

private final class StubTranslationURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let google = request.url?.host == "translate.googleapis.com"
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "q" })?.value
        let limited = query == "Rate limit"
        let body: String
        if google {
            body = #"[[["我读了一本书。","I read a book.",null,null,1]],null,"en"]"#
        } else if limited {
            body = #"{"responseData":{"translatedText":"Rate limit"},"responseStatus":200,"quotaFinished":true}"#
        } else if query == "Hello" {
            body = #"{"responseData":{"translatedText":"你好"},"responseStatus":200,"quotaFinished":false}"#
        } else {
            body = #"{"responseData":{"translatedText":"I read a book."},"responseStatus":200,"quotaFinished":false}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: google && limited ? 429 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class StubHokkienURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"h":[{"T":"tsia̍h","d":[{"f":"`吃~。"}]}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class StubDictionaryURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let isFallback = request.url?.host == "englishdictionaryapi.com"
        let status = isFallback ? 200 : 503
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if isFallback {
            let body = #"{"word":"context","pronunciation":{"ipa":"/ˈkɒn.tɛkst/","audioUrl":null},"partsOfSpeech":[{"partOfSpeech":"noun","senses":[{"definition":"The surrounding text.","example":"Learn words in context."}]}]}"#
            client?.urlProtocol(self, didLoad: Data(body.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

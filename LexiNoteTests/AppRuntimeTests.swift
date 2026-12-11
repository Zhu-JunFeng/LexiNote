import AppKit
import SwiftData
import SwiftUI
import UserNotifications
import XCTest
@testable import LexiNote

@MainActor
final class AppRuntimeTests: XCTestCase {
    func testHostRunsWithIsolatedTestConfiguration() {
        XCTAssertNotNil(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"])
    }

    func testLookupPanelOpensAndCloses() throws {
        let container = try ModelContainer(for: VocabWord.self, LookupCache.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let runtime = AppRuntime.shared
        runtime.start(container: container)

        runtime.showLookup()
        let panel = NSApp.windows.first { $0.title == "LexiNote" }
        XCTAssertNotNil(panel)
        XCTAssertEqual(panel?.isVisible, true)
        XCTAssertEqual(panel?.frame.size, NSSize(width: 820, height: 600))

        runtime.push(.library)
        let libraryPanel = NSApp.windows.first { $0.title == "LexiNote" }
        XCTAssertTrue(panel === libraryPanel)
        XCTAssertEqual(libraryPanel?.frame.size, NSSize(width: 820, height: 600))

        panel?.setFrame(NSRect(x: 100, y: 100, width: 900, height: 650), display: false)
        runtime.push(.review)
        XCTAssertEqual(panel?.frame.size, NSSize(width: 900, height: 650))

        runtime.backOrHide()
        XCTAssertTrue(panel === NSApp.windows.first { $0.title == "LexiNote" })
        XCTAssertEqual(panel?.frame.size, NSSize(width: 900, height: 650))

        panel?.setFrame(NSRect(x: 100, y: 100, width: 820, height: 600), display: false)

        runtime.hide()
        XCTAssertEqual(panel?.isVisible, false)
    }

    func testClipboardQueryAcceptsShortEnglishAndRejectsOtherContent() {
        XCTAssertEqual(ClipboardQuery.normalized("  taking   off  "), "taking off")
        XCTAssertEqual(ClipboardQuery.normalized("context."), "context")
        XCTAssertNil(ClipboardQuery.normalized("first\nsecond"))
        XCTAssertNil(ClipboardQuery.normalized("https://example.com"))
        XCTAssertNil(ClipboardQuery.normalized("hello@example.com"))
        XCTAssertNil(ClipboardQuery.normalized(""))
    }

    func testTranslationShortcutAcceptsSentencesWithoutSavingThemAsWords() {
        XCTAssertEqual(TranslationInput.normalized("  我今天读了一本书。  "), "我今天读了一本书。")
        XCTAssertEqual(TranslationInput.normalized("I read a book.\nIt was useful."),
                       "I read a book.\nIt was useful.")
        XCTAssertNil(ClipboardQuery.normalized("I read a book.\nIt was useful."))
        XCTAssertNil(TranslationInput.normalized("https://example.com"))
    }

    @available(macOS 15, *)
    func testTranslationSelectionAcceptsEnglishWordsOnly() {
        let text = "Please review the running shoes today."
        let phrase = text.range(of: "running shoes")!
        let selection = TextSelection(range: phrase)
        XCTAssertEqual(TranslationSelectionQuery.englishWord(in: text, selection: selection), "running shoes")

        let chinese = "请检查译文"
        let chineseSelection = TextSelection(range: chinese.startIndex..<chinese.endIndex)
        XCTAssertNil(TranslationSelectionQuery.englishWord(in: chinese, selection: chineseSelection))
        XCTAssertNil(TranslationSelectionQuery.englishWord(in: text, selection: nil))
    }

    @available(macOS 15, *)
    func testTranslationCancellationAndOfflineFallback() {
        XCTAssertTrue(TranslationFailure.isCancellation(CancellationError()))
        XCTAssertTrue(TranslationFailure.isCancellation(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertTrue(TranslationFailure.isCancellation(NSError(
            domain: "Translation", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The operation was cancelled."])))
        XCTAssertFalse(TranslationFailure.isCancellation(NSError(domain: "test", code: 42)))
        XCTAssertEqual(TranslationDictionaryFallback.term("Bearer", sourceCode: "auto", targetCode: "zh"),
                       "Bearer")
        XCTAssertNil(TranslationDictionaryFallback.term("Bearer", sourceCode: "auto", targetCode: "fr"))
        XCTAssertNil(TranslationDictionaryFallback.term("你好", sourceCode: "auto", targetCode: "zh"))
        XCTAssertEqual(TranslationLanguage.code(for: Locale.Language(identifier: "en")), "en")
        XCTAssertEqual(TranslationLanguage.code(for: Locale.Language(identifier: "zh-Hant-TW")), "zh-TW")
        XCTAssertEqual(TranslationLanguage.reverseTargetCode(sourceCode: "auto", targetCode: "zh",
                                                              detectedSourceCode: "en"), "en")
        XCTAssertEqual(TranslationLanguage.reverseTargetCode(sourceCode: "auto", targetCode: "zh",
                                                              detectedSourceCode: "zh"), "en")
        XCTAssertEqual(TranslationLanguage.reverseTargetCode(sourceCode: "ja", targetCode: "zh",
                                                              detectedSourceCode: nil), "ja")
    }

    func testClipboardLookupReturnsToSamePanelAndRejectsInvalidContent() throws {
        let container = try ModelContainer(for: VocabWord.self, LookupCache.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let runtime = AppRuntime.shared
        runtime.start(container: container)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        runtime.open(.library)
        let panel = NSApp.windows.first { $0.title == "LexiNote" }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("running shoes", forType: .string))
        runtime.showLookupFromClipboard(pasteboard: pasteboard)
        XCTAssertEqual(runtime.page, .lookup)
        XCTAssertEqual(runtime.lookupRequest?.term, "running shoes")
        XCTAssertTrue(panel === NSApp.windows.first { $0.title == "LexiNote" })

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("https://example.com", forType: .string))
        runtime.showLookupFromClipboard(pasteboard: pasteboard)
        XCTAssertEqual(runtime.lookupRequest?.term, "")
        runtime.hide()
    }

    func testGlobalShortcutsCannotBeIdentical() throws {
        let container = try ModelContainer(for: VocabWord.self, LookupCache.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let runtime = AppRuntime.shared
        runtime.start(container: container)
        let previous = runtime.saveShortcut
        runtime.updateSaveShortcut(runtime.shortcut)
        XCTAssertEqual(runtime.saveShortcut, previous)
        XCTAssertNotNil(runtime.hotkeyError)

        runtime.setRecommendationShortcutEnabled(false)
        let previousRecommendation = runtime.recommendationShortcut
        runtime.updateRecommendationShortcut(runtime.shortcut)
        XCTAssertEqual(runtime.recommendationShortcut, previousRecommendation)
        XCTAssertNotNil(runtime.hotkeyError)

        let previousLookup = runtime.shortcut
        runtime.updateShortcut(runtime.recommendationShortcut)
        XCTAssertEqual(runtime.shortcut, previousLookup)
        XCTAssertNotNil(runtime.hotkeyError)
    }

    func testRecommendationPreferenceMigrationPreservesExistingUsers() {
        let suite = "LexiNoteTests.recommendation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        RecommendationPreferenceMigration.initializeIfNeeded(defaults: defaults, hasExistingData: true)
        XCTAssertFalse(defaults.bool(forKey: RecommendationService.enabledKey))

        defaults.set(true, forKey: RecommendationService.enabledKey)
        RecommendationPreferenceMigration.initializeIfNeeded(defaults: defaults, hasExistingData: true)
        XCTAssertTrue(defaults.bool(forKey: RecommendationService.enabledKey))

        defaults.removeObject(forKey: RecommendationService.enabledKey)
        RecommendationPreferenceMigration.initializeIfNeeded(defaults: defaults, hasExistingData: false)
        XCTAssertTrue(defaults.bool(forKey: RecommendationService.enabledKey))
    }

    @MainActor
    func testNotificationPermissionErrorShowsSettingsGuidance() {
        let denied = NSError(domain: UNErrorDomain,
                             code: UNError.Code.notificationsNotAllowed.rawValue)
        XCTAssertTrue(RecommendationService.isPermissionError(denied))
        let message = RecommendationService.authorizationErrorMessage(denied)
        XCTAssertTrue(message.contains("系统设置"))
        XCTAssertFalse(message.contains("UNErrorDomain"))
        XCTAssertFalse(RecommendationService.isPermissionError(NSError(domain: "test", code: 1)))
    }

    func testRecommendationHotkeyRegistrationFollowsSwitch() throws {
        let container = try ModelContainer(for: VocabWord.self, LookupCache.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let runtime = AppRuntime.shared
        runtime.start(container: container)
        runtime.setRecommendationShortcutEnabled(false)
        XCTAssertFalse(runtime.isRecommendationShortcutActive)
        runtime.setRecommendationShortcutEnabled(true)
        XCTAssertTrue(runtime.isRecommendationShortcutActive, runtime.hotkeyError ?? "")
        runtime.setRecommendationShortcutEnabled(false)
        XCTAssertFalse(runtime.isRecommendationShortcutActive)
    }

    func testNotificationRoutesToRecommendedOrSavedWord() {
        let id = UUID()
        XCTAssertEqual(RecommendationNotificationRoute.page(for: ["kind": "newWord", "term": "coherent"]),
                       .recommendation("coherent"))
        XCTAssertEqual(RecommendationNotificationRoute.page(for: ["kind": "review", "id": id.uuidString]),
                       .word(id))
        XCTAssertNil(RecommendationNotificationRoute.page(for: ["kind": "review", "id": "invalid"]))
    }
}

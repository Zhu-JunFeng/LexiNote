import AppKit
import NaturalLanguage
import SwiftUI
import Translation

@available(macOS 15, *)
enum TranslationSelectionQuery {
    static func englishWord(in text: String, selection: TextSelection?) -> String? {
        guard let selection,
              case .selection(let range) = selection.indices,
              !range.isEmpty else { return nil }
        return ClipboardQuery.normalized(String(text[range]))
    }
}

@available(macOS 15, *)
enum TranslationFailure {
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let value = error as NSError
        if value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled { return true }
        if value.domain == NSCocoaErrorDomain && value.code == NSUserCancelledError { return true }
        if #available(macOS 26, *), TranslationError.alreadyCancelled ~= error { return true }
        let description = error.localizedDescription.lowercased()
        return description.contains("cancelled") || description.contains("canceled") || description.contains("已取消")
    }
}

@available(macOS 15, *)
enum TranslationDictionaryFallback {
    static func term(_ text: String, sourceCode: String, targetCode: String) -> String? {
        guard (sourceCode == "auto" || sourceCode == "en"), targetCode == "zh" else { return nil }
        return ClipboardQuery.normalized(text)
    }
}

/// Multilingual translation shares the Translation page with English lookup;
/// sentences are never automatically added to the English word book.
struct TranslationView: View {
    let onLookupWord: (String) -> Void
    let onSaveWord: (String) -> Void

    var body: some View {
        if #available(macOS 15, *) {
            SystemTranslationView(onLookupWord: onLookupWord, onSaveWord: onSaveWord)
        } else {
            ContentUnavailableView(
                "需要 macOS 15 或更新版本",
                systemImage: "translate",
                description: Text("系统多语言翻译需要 macOS 15；英文单词翻译仍可使用。")
            )
        }
    }
}

@available(macOS 15, *)
private struct SystemTranslationView: View {
    let onLookupWord: (String) -> Void
    let onSaveWord: (String) -> Void

    @AppStorage("LexiNote.translationSource") private var sourceCode = "en"
    @AppStorage("LexiNote.translationTarget") private var targetCode = "zh"
    @AppStorage("LexiNote.bilingualDefaultMigrated") private var bilingualDefaultMigrated = false
    @State private var sourceText = ""
    @State private var sourceSelection: TextSelection?
    @State private var translatedText = ""
    @State private var translatedSelection = ""
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var isTranslating = false
    @State private var automaticTranslationTask: Task<Void, Never>?
    @State private var activeTranslationTask: Task<Void, Never>?
    @State private var detectedSourceCode: String?
    @State private var awaitingInputAfterSwap = false
    @State private var pendingText = ""
    @State private var pendingRequestID = UUID()
    @State private var requestID = UUID()
    @State private var configuration: TranslationSession.Configuration?

    private let maxCharacters = 2_000
    private let dictionary = DictionaryService()

    private var selectedSourceWord: String? {
        TranslationSelectionQuery.englishWord(in: sourceText, selection: sourceSelection)
    }

    private var selectedTranslatedWord: String? {
        ClipboardQuery.normalized(translatedSelection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("翻译词语或短句，译文不会自动加入英语单词本。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Picker("源语言", selection: $sourceCode) {
                    Text("自动识别").tag("auto")
                    ForEach(TranslationLanguage.common) { language in
                        Text(language.name).tag(language.code)
                    }
                }
                .frame(maxWidth: .infinity)
                Button(action: swapLanguages) {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .help("交换语言与文本")
                Picker("目标语言", selection: $targetCode) {
                    ForEach(TranslationLanguage.common) { language in
                        Text(language.name).tag(language.code)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            HStack(alignment: .top, spacing: 14) {
                sourcePanel
                translatedPanel
            }

            Text("选中原文或译文中的英文单词、短语，可直接翻译或加入单词本。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Text("内置英语词典可离线翻译词语；其他翻译使用已安装的 macOS 语言包。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(sourceText.count)/\(maxCharacters)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(sourceText.count > maxCharacters ? .red : .secondary)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if let statusMessage {
                Text(statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if isTranslating { ProgressView("正在翻译…").controlSize(.small) }
                Spacer()
                Button("复制译文") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(translatedText, forType: .string)
                }
                .disabled(translatedText.isEmpty)
                Button("翻译") { translate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isTranslating || sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .background(LexiStyle.page)
        .translationTask(configuration) { session in
            let text = pendingText
            let id = pendingRequestID
            guard id == requestID else { return }
            await performTranslation(using: session, text: text, id: id)
        }
        .onAppear {
            if !bilingualDefaultMigrated {
                if sourceCode == "auto" && targetCode == "zh" { sourceCode = "en" }
                bilingualDefaultMigrated = true
            }
        }
        .onChange(of: sourceCode) { _, _ in languageChanged() }
        .onChange(of: targetCode) { _, _ in languageChanged() }
        .onChange(of: sourceText) { _, _ in
            awaitingInputAfterSwap = false
            detectedSourceCode = nil
            resetResult()
            scheduleAutomaticTranslation()
        }
    }

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("原文").font(.callout.weight(.semibold))
            TextEditor(text: $sourceText, selection: $sourceSelection)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(LexiStyle.canvas, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(LexiStyle.rule))
            selectedWordActions(selectedSourceWord)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var translatedPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("译文").font(.callout.weight(.semibold))
            SelectableTranslationText(text: translatedText, selectedText: $translatedSelection)
                .background(LexiStyle.canvas, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(LexiStyle.rule))
            selectedWordActions(selectedTranslatedWord)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func selectedWordActions(_ term: String?) -> some View {
        HStack(spacing: 12) {
            Button("翻译选中词") {
                if let term { onLookupWord(term) }
            }
            Button("加入单词本") {
                if let term { onSaveWord(term) }
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .disabled(term == nil)
    }

    private func translate() {
        awaitingInputAfterSwap = false
        automaticTranslationTask?.cancel()
        automaticTranslationTask = nil
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.count <= maxCharacters else {
            errorMessage = "一次最多翻译 \(maxCharacters) 个字符。"
            return
        }
        guard sourceCode == "auto" || sourceCode != targetCode else {
            errorMessage = "请选择不同的源语言和目标语言。"
            return
        }
        guard let target = TranslationLanguage.common.first(where: { $0.code == targetCode }) else { return }
        let source = TranslationLanguage.common.first(where: { $0.code == sourceCode })
        errorMessage = nil
        statusMessage = nil
        translatedText = ""
        requestID = UUID()
        configuration = nil
        isTranslating = true
        let id = requestID
        activeTranslationTask?.cancel()
        activeTranslationTask = Task { @MainActor in
            let sourceLanguage: Locale.Language
            if let source {
                sourceLanguage = Locale.Language(identifier: source.code)
            } else if let recognized = NLLanguageRecognizer.dominantLanguage(for: text),
                      let supported = TranslationLanguage.code(for: Locale.Language(identifier: recognized.rawValue)) {
                sourceLanguage = Locale.Language(identifier: supported)
            } else {
                isTranslating = false
                errorMessage = "无法自动识别源语言，请手动选择后重试。"
                return
            }
            let targetLanguage = Locale.Language(identifier: target.code)
            let availability = LanguageAvailability()
            let status = await availability.status(from: sourceLanguage, to: targetLanguage)
            guard id == requestID, !Task.isCancelled else { return }
            guard status == .installed else {
                await showLocalFallback(text, id: id)
                guard id == requestID else { return }
                isTranslating = false
                if translatedText.isEmpty {
                    errorMessage = status == .unsupported
                        ? "macOS 不支持这组语言的系统翻译。"
                        : "这组系统语言包尚未安装。请在“系统设置 → 通用 → 语言与地区 → 翻译语言”安装后重试。"
                }
                return
            }
            if #available(macOS 26, *) {
                // This initializer cannot request language downloads.
                let session = TranslationSession(installedSource: sourceLanguage, target: targetLanguage)
                await performTranslation(using: session, text: text, id: id)
            } else {
                // Older macOS versions only vend sessions through translationTask.
                // Reach this branch only after the language pair reports installed.
                pendingText = text
                pendingRequestID = id
                configuration = TranslationSession.Configuration(source: sourceLanguage,
                                                                 target: targetLanguage)
            }
        }
    }

    private func performTranslation(using session: TranslationSession, text: String, id: UUID) async {
        do {
            let response = try await session.translate(text)
            guard id == requestID, !Task.isCancelled else { return }
            translatedText = response.targetText
            detectedSourceCode = TranslationLanguage.code(for: response.sourceLanguage)
            translatedSelection = ""
            isTranslating = false
        } catch {
            guard id == requestID, !Task.isCancelled else { return }
            await showLocalFallback(text, id: id)
            guard id == requestID else { return }
            isTranslating = false
            if translatedText.isEmpty {
                errorMessage = TranslationFailure.isCancellation(error)
                    ? "翻译已取消，可重新点击“翻译”。"
                    : "翻译失败：\(error.localizedDescription)"
            }
        }
    }

    private func showLocalFallback(_ text: String, id: UUID) async {
        guard let term = TranslationDictionaryFallback.term(text, sourceCode: sourceCode,
                                                             targetCode: targetCode) else { return }
        let entry = await dictionary.localEntry(term: term)
        guard id == requestID, !Task.isCancelled else { return }
        if let meaning = entry.chineseDefinitions.first, !meaning.isEmpty {
            translatedText = meaning
            errorMessage = nil
            statusMessage = "当前显示内置英语词典释义；整句翻译需要安装系统语言包。"
        }
    }

    private func scheduleAutomaticTranslation() {
        automaticTranslationTask?.cancel()
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxCharacters else { return }
        automaticTranslationTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled,
                  sourceText.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return }
            translate()
        }
    }

    private func swapLanguages() {
        let previousTarget = targetCode
        let inferredSource = detectedSourceCode
                ?? NLLanguageRecognizer.dominantLanguage(for: sourceText)
                    .flatMap { TranslationLanguage.code(for: Locale.Language(identifier: $0.rawValue)) }
        let reverseTarget = TranslationLanguage.reverseTargetCode(
            sourceCode: sourceCode, targetCode: previousTarget, detectedSourceCode: inferredSource)
        let previousTranslation = translatedText
        awaitingInputAfterSwap = previousTranslation.isEmpty
        sourceCode = previousTarget
        targetCode = reverseTarget
        sourceSelection = nil
        translatedSelection = ""
        if !previousTranslation.isEmpty {
            sourceText = previousTranslation
        } else {
            statusMessage = "已交换语言；请确认原文与源语言相符，再继续翻译。"
        }
    }

    private func languageChanged() {
        resetResult()
        if awaitingInputAfterSwap {
            statusMessage = "已交换语言；请确认原文与源语言相符，再继续翻译。"
        } else {
            scheduleAutomaticTranslation()
        }
    }

    private func resetResult() {
        automaticTranslationTask?.cancel()
        automaticTranslationTask = nil
        activeTranslationTask?.cancel()
        activeTranslationTask = nil
        requestID = UUID()
        configuration = nil
        isTranslating = false
        translatedText = ""
        translatedSelection = ""
        errorMessage = nil
        statusMessage = nil
    }
}

private struct SelectableTranslationText: NSViewRepresentable {
    let text: String
    @Binding var selectedText: String

    func makeCoordinator() -> Coordinator { Coordinator(selectedText: $selectedText) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.delegate = context.coordinator
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.selectedText = $selectedText
        let displayedText = text.isEmpty ? "译文会显示在这里" : text
        guard let textView = scrollView.documentView as? NSTextView,
              textView.string != displayedText else { return }
        textView.string = displayedText
        textView.textColor = text.isEmpty ? .secondaryLabelColor : .labelColor
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var selectedText: Binding<String>

        init(selectedText: Binding<String>) { self.selectedText = selectedText }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let range = textView.selectedRange()
            let value = (textView.string as NSString)
            selectedText.wrappedValue = range.length > 0 && NSMaxRange(range) <= value.length
                ? value.substring(with: range) : ""
        }
    }
}

struct TranslationLanguage: Identifiable {
    let code: String
    let name: String
    var id: String { code }

    static func reverseTargetCode(sourceCode: String, targetCode: String,
                                  detectedSourceCode: String?) -> String {
        guard sourceCode == "auto" else { return sourceCode }
        let fallback = targetCode == "en" ? "zh" : "en"
        return detectedSourceCode == targetCode ? fallback : detectedSourceCode ?? fallback
    }

    static func code(for language: Locale.Language) -> String? {
        let identifier = language.minimalIdentifier.lowercased()
        if identifier.hasPrefix("zh") {
            return identifier.contains("hant") || identifier.contains("tw") ? "zh-TW" : "zh"
        }
        let base = language.languageCode?.identifier
        return common.first { Locale.Language(identifier: $0.code).languageCode?.identifier == base }?.code
    }

    static let common: [Self] = [
        .init(code: "zh", name: "简体中文"),
        .init(code: "zh-TW", name: "繁体中文"),
        .init(code: "en", name: "英语"),
        .init(code: "ja", name: "日语"),
        .init(code: "ko", name: "韩语"),
        .init(code: "fr", name: "法语"),
        .init(code: "de", name: "德语"),
        .init(code: "es", name: "西班牙语"),
        .init(code: "it", name: "意大利语"),
        .init(code: "pt", name: "葡萄牙语"),
        .init(code: "ru", name: "俄语"),
        .init(code: "vi", name: "越南语")
    ]
}

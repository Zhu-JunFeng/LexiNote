import AppKit
import NaturalLanguage
import SwiftData
import SwiftUI
import Translation

enum BilingualDirection {
    static func source(for text: String) -> String? {
        let han = text.unicodeScalars.filter { (0x3400...0x9FFF).contains(Int($0.value)) }.count
        let latin = text.unicodeScalars.filter { (65...90).contains(Int($0.value)) || (97...122).contains(Int($0.value)) }.count
        if han > 0 && han >= latin { return "zh" }
        if latin > 0 { return "en" }
        return nil
    }

    static func target(for source: String) -> String { source == "zh" ? "en" : "zh" }
}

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

/// Word definitions and sentence translation share one input and one result area.
struct TranslationView: View {
    let isActive: Bool
    let onLookupWord: (String) -> Void
    let onSaveWord: (String) -> Void

    var body: some View {
        if #available(macOS 15, *) {
            SystemTranslationView(isActive: isActive, onLookupWord: onLookupWord, onSaveWord: onSaveWord)
        } else {
            OnlineOnlyTranslationView(isActive: isActive, onLookupWord: onLookupWord, onSaveWord: onSaveWord)
        }
    }
}

@available(macOS 15, *)
private struct SystemTranslationView: View {
    let isActive: Bool
    let onLookupWord: (String) -> Void
    let onSaveWord: (String) -> Void

    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var runtime = AppRuntime.shared
    @AppStorage("LexiNote.autoRecordToLibrary") private var autoRecordToLibrary = true
    @AppStorage("LexiNote.automaticBilingualTranslation") private var automaticBilingual = true
    @State private var sourceCode = "en"
    @State private var targetCode = "zh"
    @State private var sourceText = ""
    @State private var sourceSelection: TextSelection?
    @State private var translatedText = ""
    @State private var translatedSelection = ""
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var isTranslating = false
    @State private var automaticTranslationTask: Task<Void, Never>?
    @State private var activeTranslationTask: Task<Void, Never>?
    @State private var awaitingInputAfterSwap = false
    @State private var pendingText = ""
    @State private var pendingRequestID = UUID()
    @State private var pendingSourceCode = "en"
    @State private var pendingTargetCode = "zh"
    @State private var requestID = UUID()
    @State private var configuration: TranslationSession.Configuration?
    @FocusState private var sourceFocused: Bool
    @State private var dictionaryEntry: DictionaryEntry?
    @State private var savedWord: VocabWord?

    private let maxCharacters = 2_000
    private let dictionary = DictionaryService()
    private let online = OnlineTranslationService()

    private var selectedSourceWord: String? {
        TranslationSelectionQuery.englishWord(in: sourceText, selection: sourceSelection)
    }

    private var selectedTranslatedWord: String? {
        ClipboardQuery.normalized(translatedSelection)
    }

    private var displayedSourceCode: String {
        automaticBilingual ? (BilingualDirection.source(for: sourceText) ?? sourceCode) : sourceCode
    }

    private var displayedTargetCode: String {
        automaticBilingual && BilingualDirection.source(for: sourceText) != nil
            ? BilingualDirection.target(for: displayedSourceCode) : targetCode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Picker("源语言", selection: Binding(get: { displayedSourceCode }, set: { sourceCode = $0 })) {
                    ForEach(TranslationLanguage.common) { language in
                        Text(language.name).tag(language.code)
                    }
                }
                .frame(maxWidth: .infinity)
                .disabled(automaticBilingual)
                Button(action: swapLanguages) {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .help("交换语言与文本")
                .disabled(automaticBilingual && translatedText.isEmpty)
                Picker("目标语言", selection: Binding(get: { displayedTargetCode }, set: { targetCode = $0 })) {
                    ForEach(TranslationLanguage.common) { language in
                        Text(language.name).tag(language.code)
                    }
                }
                .frame(maxWidth: .infinity)
                .disabled(automaticBilingual)
            }

            HStack(alignment: .top, spacing: 14) {
                sourcePanel
                translatedPanel
            }

            if let dictionaryEntry, dictionaryEntry.hasDefinition {
                HStack(spacing: 12) {
                    Text(dictionaryEntry.term).font(.callout.weight(.semibold))
                    if let phonetic = dictionaryEntry.phonetic { Text(phonetic).foregroundStyle(.secondary) }
                    if let sense = dictionaryEntry.englishSenses.first {
                        Text(sense.englishDefinition).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(savedWord == nil ? "查看词义" : "查看已收藏词卡") {
                        onLookupWord(dictionaryEntry.term)
                    }
                    .font(.caption)
                }
            }

            HStack {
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
            await performTranslation(using: session, text: text, source: pendingSourceCode,
                                     target: pendingTargetCode, id: id)
        }
        .onAppear { if isActive { sourceFocused = true } }
        .onChange(of: isActive) { _, active in if active { sourceFocused = true } }
        .onReceive(NotificationCenter.default.publisher(for: .lexiFocusLookup)) { _ in
            if isActive { sourceFocused = true }
        }
        .onChange(of: automaticBilingual) { _, _ in languageChanged() }
        .onChange(of: sourceCode) { _, _ in languageChanged() }
        .onChange(of: targetCode) { _, _ in languageChanged() }
        .onChange(of: sourceText) { _, _ in
            awaitingInputAfterSwap = false
            resetResult()
            scheduleAutomaticTranslation()
        }
        .onChange(of: runtime.lookupRequest?.id) { _, _ in
            guard let request = runtime.lookupRequest, !request.openComposerWhenMissing else { return }
            sourceText = request.term
            sourceFocused = true
            if !request.term.isEmpty { translate() }
        }
        .onChange(of: runtime.saveShortcutID) { _, _ in
            guard runtime.page == .lookup, isActive else { return }
            if let term = selectedSourceWord ?? selectedTranslatedWord ?? dictionaryEntry?.term {
                onSaveWord(term)
            } else if !sourceText.contains(where: \.isWhitespace),
                      let term = ClipboardQuery.normalized(sourceText) {
                onSaveWord(term)
            }
        }
    }

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("原文").font(.callout.weight(.semibold))
            TextEditor(text: $sourceText, selection: $sourceSelection)
                .font(.body)
                .focused($sourceFocused)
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
        guard let actualSource = automaticBilingual ? BilingualDirection.source(for: text) : sourceCode else {
            errorMessage = "无法识别中文或英文，请手动选择语言。"
            return
        }
        let actualTarget = automaticBilingual ? BilingualDirection.target(for: actualSource) : targetCode
        guard actualSource != actualTarget else {
            errorMessage = "请选择不同的源语言和目标语言。"
            return
        }
        errorMessage = nil
        statusMessage = nil
        translatedText = ""
        dictionaryEntry = nil
        savedWord = nil
        requestID = UUID()
        configuration = nil
        isTranslating = true
        let id = requestID
        activeTranslationTask?.cancel()
        activeTranslationTask = Task { @MainActor in
            if actualSource == "en", actualTarget == "zh",
               let term = ClipboardQuery.normalized(text) {
                let preferred = await dictionary.preferredTerm(for: term)
                guard id == requestID, !Task.isCancelled else { return }
                let local = await dictionary.localEntry(term: preferred)
                guard id == requestID, !Task.isCancelled else { return }
                if let meaning = local.chineseDefinitions.first, !meaning.isEmpty {
                    showDictionary(local, id: id)
                    // Fill in audio and examples without blocking the local result.
                    Task { @MainActor in
                        let fresh = await dictionary.lookupResolved(original: term, preferred: preferred)
                        guard id == requestID, fresh.hasDefinition else { return }
                        dictionaryEntry = fresh
                    }
                    return
                }
                if !term.contains(" ") {
                    let fresh = await dictionary.lookupResolved(original: term, preferred: preferred)
                    guard id == requestID, !Task.isCancelled else { return }
                    if let meaning = fresh.chineseDefinitions.first, !meaning.isEmpty {
                        showDictionary(fresh, id: id)
                        return
                    }
                }
            }

            let sourceLanguage = Locale.Language(identifier: actualSource)
            let targetLanguage = Locale.Language(identifier: actualTarget)
            let availability = LanguageAvailability()
            let status = await availability.status(from: sourceLanguage, to: targetLanguage)
            guard id == requestID, !Task.isCancelled else { return }
            guard status == .installed else {
                await showOnlineFallback(text, from: actualSource, to: actualTarget, id: id)
                return
            }
            if #available(macOS 26, *) {
                // This initializer cannot request language downloads.
                let session = TranslationSession(installedSource: sourceLanguage, target: targetLanguage)
                await performTranslation(using: session, text: text, source: actualSource,
                                         target: actualTarget, id: id)
            } else {
                // Older macOS versions only vend sessions through translationTask.
                // Reach this branch only after the language pair reports installed.
                pendingText = text
                pendingRequestID = id
                pendingSourceCode = actualSource
                pendingTargetCode = actualTarget
                configuration = TranslationSession.Configuration(source: sourceLanguage,
                                                                 target: targetLanguage)
            }
        }
    }

    private func performTranslation(using session: TranslationSession, text: String,
                                    source: String, target: String, id: UUID) async {
        do {
            let response = try await session.translate(text)
            guard id == requestID, !Task.isCancelled else { return }
            translatedText = response.targetText
            translatedSelection = ""
            isTranslating = false
            recordTranslatedSingleWord(text, meaning: response.targetText, source: source, target: target)
        } catch {
            guard id == requestID, !Task.isCancelled else { return }
            await showOnlineFallback(text, from: source, to: target, id: id)
        }
    }

    private func showOnlineFallback(_ text: String, from source: String, to target: String, id: UUID) async {
        do {
            let result = try await online.translate(text, from: source, to: target)
            guard id == requestID, !Task.isCancelled else { return }
            translatedText = result.text
            recordTranslatedSingleWord(text, meaning: result.text, source: source, target: target)
            isTranslating = false
        } catch {
            guard id == requestID, !Task.isCancelled else { return }
            isTranslating = false
            errorMessage = "翻译失败：\(error.localizedDescription)"
        }
    }

    private func showDictionary(_ entry: DictionaryEntry, id: UUID) {
        guard id == requestID, let meaning = entry.chineseDefinitions.first else { return }
        dictionaryEntry = entry
        translatedText = meaning
        isTranslating = false
        recordWord(entry.term, chineseMeaning: meaning,
                   englishMeaning: entry.englishSenses.first?.englishDefinition ?? "",
                   phonetic: entry.phonetic ?? "")
    }

    private func recordTranslatedSingleWord(_ text: String, meaning: String,
                                             source: String, target: String) {
        guard source == "en", target == "zh", !text.contains(where: \.isWhitespace),
              let term = ClipboardQuery.normalized(text),
              !meaning.isEmpty, meaning.caseInsensitiveCompare(term) != .orderedSame else { return }
        recordWord(term, chineseMeaning: meaning, englishMeaning: "", phonetic: "")
    }

    private func recordWord(_ term: String, chineseMeaning: String,
                            englishMeaning: String, phonetic: String) {
        let key = VocabWord.normalize(term)
        let descriptor = FetchDescriptor<VocabWord>(predicate: #Predicate { $0.normalizedTerm == key })
        if let existing = try? modelContext.fetch(descriptor).first {
            savedWord = existing
            return
        }
        guard autoRecordToLibrary, !chineseMeaning.isEmpty else { return }
        let word = VocabWord(term: term, chineseMeaning: chineseMeaning,
                             englishMeaning: englishMeaning, phonetic: phonetic)
        modelContext.insert(word)
        do {
            try modelContext.save()
            savedWord = word
        } catch {
            modelContext.delete(word)
            statusMessage = "自动加入单词本失败：\(error.localizedDescription)"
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
        let previousTranslation = translatedText
        awaitingInputAfterSwap = previousTranslation.isEmpty
        if !automaticBilingual {
            let previousTarget = targetCode
            targetCode = sourceCode
            sourceCode = previousTarget
        }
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
        dictionaryEntry = nil
        savedWord = nil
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

/// macOS 14 has no Translation framework; the same page uses the online providers.
private struct OnlineOnlyTranslationView: View {
    let isActive: Bool
    let onLookupWord: (String) -> Void
    let onSaveWord: (String) -> Void

    @ObservedObject private var runtime = AppRuntime.shared
    @Environment(\.modelContext) private var modelContext
    @AppStorage("LexiNote.autoRecordToLibrary") private var autoRecordToLibrary = true
    @AppStorage("LexiNote.automaticBilingualTranslation") private var automaticBilingual = true
    @State private var sourceText = ""
    @State private var sourceSelection = ""
    @State private var translatedText = ""
    @State private var translatedSelection = ""
    @State private var statusMessage: String?
    @State private var isTranslating = false
    @State private var sourceCode = "en"
    @State private var targetCode = "zh"
    @State private var automaticTask: Task<Void, Never>?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestID = UUID()

    private let dictionary = DictionaryService()
    private let online = OnlineTranslationService()

    private var displayedSourceCode: String {
        automaticBilingual ? (BilingualDirection.source(for: sourceText) ?? sourceCode) : sourceCode
    }

    private var displayedTargetCode: String {
        automaticBilingual && BilingualDirection.source(for: sourceText) != nil
            ? BilingualDirection.target(for: displayedSourceCode) : targetCode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("源语言", selection: Binding(get: { displayedSourceCode }, set: { sourceCode = $0 })) {
                    ForEach(TranslationLanguage.common) { Text($0.name).tag($0.code) }
                }
                .disabled(automaticBilingual)
                Button {
                    if !automaticBilingual { swap(&sourceCode, &targetCode) }
                    if !translatedText.isEmpty { sourceText = translatedText }
                } label: { Image(systemName: "arrow.left.arrow.right") }
                .disabled(automaticBilingual && translatedText.isEmpty)
                Picker("目标语言", selection: Binding(get: { displayedTargetCode }, set: { targetCode = $0 })) {
                    ForEach(TranslationLanguage.common) { Text($0.name).tag($0.code) }
                }
                .disabled(automaticBilingual)
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading) {
                    Text("原文").font(.callout.weight(.semibold))
                    EditableTranslationText(text: $sourceText, selectedText: $sourceSelection)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LexiStyle.rule))
                    wordActions(ClipboardQuery.normalized(sourceSelection))
                }
                VStack(alignment: .leading) {
                    Text("译文").font(.callout.weight(.semibold))
                    SelectableTranslationText(text: translatedText, selectedText: $translatedSelection)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(LexiStyle.rule))
                    wordActions(ClipboardQuery.normalized(translatedSelection))
                }
            }
            if let statusMessage { Text(statusMessage).font(.caption).foregroundStyle(.red) }
            HStack {
                if isTranslating { ProgressView("正在翻译…").controlSize(.small) }
                Spacer()
                Button("复制译文") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(translatedText, forType: .string)
                }.disabled(translatedText.isEmpty)
                Button("翻译") { translate() }.buttonStyle(.borderedProminent)
                    .disabled(sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .background(LexiStyle.page)
        .onChange(of: sourceText) { _, _ in schedule() }
        .onChange(of: automaticBilingual) { _, _ in schedule() }
        .onChange(of: sourceCode) { _, _ in schedule() }
        .onChange(of: targetCode) { _, _ in schedule() }
        .onChange(of: runtime.lookupRequest?.id) { _, _ in
            guard let request = runtime.lookupRequest, !request.openComposerWhenMissing else { return }
            sourceText = request.term
            if !request.term.isEmpty { translate() }
        }
        .onChange(of: runtime.saveShortcutID) { _, _ in
            guard runtime.page == .lookup, isActive else { return }
            let wholeWord = sourceText.contains(where: \.isWhitespace) ? nil : ClipboardQuery.normalized(sourceText)
            if let term = ClipboardQuery.normalized(sourceSelection)
                ?? ClipboardQuery.normalized(translatedSelection)
                ?? wholeWord {
                onSaveWord(term)
            }
        }
    }

    private func wordActions(_ term: String?) -> some View {
        HStack {
            Button("翻译选中词") { if let term { onLookupWord(term) } }
            Button("加入单词本") { if let term { onSaveWord(term) } }
            Spacer()
        }
        .font(.caption)
        .disabled(term == nil)
    }

    private func schedule() {
        automaticTask?.cancel()
        activeTask?.cancel()
        requestID = UUID()
        translatedText = ""
        statusMessage = nil
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        automaticTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, sourceText.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return }
            translate()
        }
    }

    private func translate() {
        automaticTask?.cancel()
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.count <= 2_000 else { statusMessage = "一次最多翻译 2000 个字符。"; return }
        guard let source = automaticBilingual ? BilingualDirection.source(for: text) : sourceCode else {
            statusMessage = "无法识别中文或英文，请手动选择语言。"
            return
        }
        let target = automaticBilingual ? BilingualDirection.target(for: source) : targetCode
        guard source != target else { statusMessage = "请选择不同的源语言和目标语言。"; return }
        activeTask?.cancel()
        requestID = UUID()
        let id = requestID
        isTranslating = true
        statusMessage = nil
        translatedText = ""
        activeTask = Task { @MainActor in
            if source == "en", target == "zh", let term = ClipboardQuery.normalized(text) {
                let preferred = await dictionary.preferredTerm(for: term)
                let entry = await dictionary.localEntry(term: preferred)
                guard id == requestID, !Task.isCancelled else { return }
                if let meaning = entry.chineseDefinitions.first, !meaning.isEmpty {
                    translatedText = meaning
                    isTranslating = false
                    recordWord(entry.term, meaning: meaning)
                    return
                }
            }
            do {
                let result = try await online.translate(text, from: source, to: target)
                guard id == requestID, !Task.isCancelled else { return }
                translatedText = result.text
                if source == "en", target == "zh", !text.contains(where: \.isWhitespace),
                   let term = ClipboardQuery.normalized(text) {
                    recordWord(term, meaning: result.text)
                }
                isTranslating = false
            } catch {
                guard id == requestID, !Task.isCancelled else { return }
                isTranslating = false
                statusMessage = "翻译失败：\(error.localizedDescription)"
            }
        }
    }

    private func recordWord(_ term: String, meaning: String) {
        guard autoRecordToLibrary else { return }
        let key = VocabWord.normalize(term)
        let descriptor = FetchDescriptor<VocabWord>(predicate: #Predicate { $0.normalizedTerm == key })
        guard (try? modelContext.fetch(descriptor).first) == nil else { return }
        let word = VocabWord(term: term, chineseMeaning: meaning)
        modelContext.insert(word)
        do { try modelContext.save() }
        catch { modelContext.delete(word) }
    }
}

private struct EditableTranslationText: NSViewRepresentable {
    @Binding var text: String
    @Binding var selectedText: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, selectedText: $selectedText) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = true
        textView.isSelectable = true
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.delegate = context.coordinator
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.selectedText = $selectedText
        guard let textView = scrollView.documentView as? NSTextView,
              textView.string != text else { return }
        textView.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var selectedText: Binding<String>
        init(text: Binding<String>, selectedText: Binding<String>) {
            self.text = text
            self.selectedText = selectedText
        }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { text.wrappedValue = view.string }
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let range = view.selectedRange()
            selectedText.wrappedValue = range.length > 0 && NSMaxRange(range) <= (view.string as NSString).length
                ? (view.string as NSString).substring(with: range) : ""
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

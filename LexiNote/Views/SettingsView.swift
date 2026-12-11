import AppKit
import Carbon
import SwiftUI

struct SettingsView: View {
    @ObservedObject private var runtime = AppRuntime.shared
    @ObservedObject private var recommendations = RecommendationService.shared
    @AppStorage("LexiNote.autoRecordToLibrary") private var autoRecordToLibrary = true
    @AppStorage("LexiNote.automaticBilingualTranslation") private var automaticBilingual = true
    @State private var isRecording = false
    @State private var isRecordingSave = false
    @State private var isRecordingRecommendation = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("偏好设置")
                        .font(.title2.weight(.semibold))
                    Text("让翻译随时顺手可用。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Toggle(isOn: $automaticBilingual) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("自动识别中英互译")
                            .font(.callout.weight(.medium))
                        Text("输入中文或英文时自动选择翻译方向；关闭后可手动选择语言。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                Toggle(isOn: $autoRecordToLibrary) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("翻译英文单词后自动加入单词本")
                            .font(.callout.weight(.medium))
                        Text("适用于英文词条和选词翻译；已有词卡不会被覆盖。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                Divider()

                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("打开翻译")
                            .font(.callout.weight(.medium))
                        Text("在其他应用中也可以使用")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(isRecording ? "请按组合键…" : runtime.shortcut.displayString) {
                        isRecording = true
                        isRecordingSave = false
                        isRecordingRecommendation = false
                    }
                    .frame(minWidth: 130)
                    ShortcutRecorder(isRecording: $isRecording) { shortcut in
                        runtime.updateShortcut(shortcut)
                    }
                    .frame(width: 1, height: 1)
                }

                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("全局加入单词本")
                            .font(.callout.weight(.medium))
                        Text("读取一次剪贴板；重复词卡直接打开")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(isRecordingSave ? "请按组合键…" : runtime.saveShortcut.displayString) {
                        isRecordingSave = true
                        isRecording = false
                        isRecordingRecommendation = false
                    }
                    .frame(minWidth: 130)
                    ShortcutRecorder(isRecording: $isRecordingSave) { shortcut in
                        runtime.updateSaveShortcut(shortcut)
                    }
                    .frame(width: 1, height: 1)
                }

                Text("点击组合键可重新录入；按 Esc 取消。窗口内 ⌘S 仍可保存当前词卡。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = runtime.hotkeyError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                Divider()

                Toggle(isOn: Binding(get: { recommendations.isEnabled },
                                     set: { recommendations.setEnabled($0) })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("随机推荐通知")
                            .font(.callout.weight(.medium))
                        Text("使用电脑时，每累计约 \(recommendations.interval.minimumMinutes)–\(recommendations.interval.maximumMinutes) 分钟推荐新词或到期复习词。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                HStack(spacing: 16) {
                    Text("随机推荐间隔")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Picker("最短", selection: Binding(
                        get: { recommendations.interval.minimumMinutes },
                        set: { recommendations.setMinimumInterval($0) }
                    )) {
                        ForEach(RecommendationInterval.allowedMinutes, id: \.self) { minutes in
                            Text("\(minutes) 分钟").tag(minutes)
                        }
                    }
                    .frame(width: 135)
                    Picker("最长", selection: Binding(
                        get: { recommendations.interval.maximumMinutes },
                        set: { recommendations.setMaximumInterval($0) }
                    )) {
                        ForEach(RecommendationInterval.allowedMinutes, id: \.self) { minutes in
                            Text("\(minutes) 分钟").tag(minutes)
                        }
                    }
                    .frame(width: 135)
                }
                Text("按电脑活跃使用时间累计；调整后重新随机安排下一次推荐。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("立即推荐单词")
                            .font(.callout.weight(.medium))
                        Text(recommendations.isEnabled ? "在其他应用中也可立即发送一条推荐通知" : "开启随机推荐通知后生效")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(isRecordingRecommendation ? "请按组合键…" : runtime.recommendationShortcut.displayString) {
                        isRecordingRecommendation = true
                        isRecording = false
                        isRecordingSave = false
                    }
                    .frame(minWidth: 130)
                    ShortcutRecorder(isRecording: $isRecordingRecommendation) { shortcut in
                        runtime.updateRecommendationShortcut(shortcut)
                    }
                    .frame(width: 1, height: 1)
                }
                if let status = recommendations.statusMessage {
                    Text(status).font(.caption).foregroundStyle(.red)
                }
                if recommendations.needsNotificationSettings {
                    Button("打开系统通知设置") { openNotificationSettings() }
                        .font(.caption)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .background(LexiStyle.canvas)
        .tint(LexiStyle.accent)
        .onChange(of: isRecording) { _, recording in
            runtime.isRecordingShortcut = recording || isRecordingSave || isRecordingRecommendation
        }
        .onChange(of: isRecordingSave) { _, recording in
            runtime.isRecordingShortcut = recording || isRecording || isRecordingRecommendation
        }
        .onChange(of: isRecordingRecommendation) { _, recording in
            runtime.isRecordingShortcut = recording || isRecording || isRecordingSave
        }
        .onDisappear { runtime.isRecordingShortcut = false }
    }

    private func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    @Binding var isRecording: Bool
    var onCapture: (HotkeyShortcut) -> Void

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.onCapture = { shortcut in
            onCapture(shortcut)
            isRecording = false
        }
        view.onCancel = { isRecording = false }
        return view
    }

    func updateNSView(_ nsView: RecorderView, context: Context) {
        nsView.onCapture = { shortcut in
            onCapture(shortcut)
            isRecording = false
        }
        nsView.onCancel = { isRecording = false }
        if isRecording {
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }

    final class RecorderView: NSView {
        var onCapture: ((HotkeyShortcut) -> Void)?
        var onCancel: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 {
                onCancel?()
                return
            }
            var modifiers: UInt32 = 0
            if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
            if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
            if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }
            if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
            guard modifiers & (UInt32(controlKey) | UInt32(optionKey) | UInt32(cmdKey)) != 0 else {
                NSSound.beep()
                return
            }
            onCapture?(HotkeyShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers))
        }
    }
}

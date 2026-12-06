//
//  TranslationView.swift
//  boringNotch
//
//  Fourth notch tab: ZH <-> EN translation with live typing, clipboard/selection trigger,
//  Vision OCR integration, Apple native offline translation, and optional custom AI API.
//

import AppKit
import Defaults
import SwiftUI
#if canImport(Translation)
import Translation
#endif

// MARK: - Fourth Tab: Translation Split View

struct TranslationView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = TranslationManager.shared
    @Default(.translationEngine) var engine
    @State private var copiedFeedback: Bool = false
    @State private var showHistory: Bool = false
    @State private var copiedHistoryID: UUID? = nil

    var body: some View {
        VStack(spacing: 6) {
            topBar

            if showHistory {
                historyPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                HStack(spacing: 8) {
                    sourcePane
                    outputPane
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            Task {
                await manager.refreshApplePackStatus()
            }
        }
        .onDisappear {
            manager.releaseKeyboardFocus()
        }
        .onChange(of: manager.isTranslating) { _, translating in
            if translating && showHistory {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showHistory = false
                }
            }
        }
        .onChange(of: manager.isRecognizingOCR) { _, recognizing in
            if recognizing && showHistory {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showHistory = false
                }
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            // Direction toggle pill (Auto / EN->ZH / ZH->EN)
            Button {
                manager.cycleDirection()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.effectiveAccent)
                    Text(manager.direction == .auto ? "自动 (\(manager.resolvedPairLabel))" : manager.direction.localizedTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.11)))
            }
            .buttonStyle(.plain)
            .help("点击切换翻译方向（自动互译 / 英→中 / 中→英）")

            // Engine indicator pill -> jump directly to Translation settings
            Button {
                manager.releaseKeyboardFocus()
                DispatchQueue.main.async {
                    SettingsWindowController.shared.showWindow(tab: "Translation")
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(engine == .customAI ? Color.purple : (manager.applePackStatus == .installed ? Color.green : Color.orange))
                        .frame(width: 5.5, height: 5.5)
                    Text(engine.shortLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.gray)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .help("点击打开翻译设置（切换苹果离线 / AI 接口）")

            // Translation history toggle pill
            Button {
                if !showHistory {
                    manager.releaseKeyboardFocus()
                }
                withAnimation(.easeInOut(duration: 0.15)) {
                    showHistory.toggle()
                }
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: showHistory ? "arrow.uturn.backward" : "clock.arrow.circlepath")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(showHistory ? "返回翻译" : (manager.history.isEmpty ? "历史" : "历史 \(manager.history.count)"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(showHistory ? Color.effectiveAccent : .white.opacity(0.85))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(showHistory ? Color.effectiveAccent.opacity(0.18) : Color.white.opacity(0.08))
                )
            }
            .buttonStyle(.plain)
            .help(showHistory ? "返回翻译框" : "查看最近 20 条翻译历史")

            if !showHistory, let status = manager.statusMessage, !status.isEmpty {
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.gray)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            if showHistory {
                if !manager.history.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            manager.clearHistory()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "trash")
                                .font(.system(size: 9.5, weight: .medium))
                            Text("清空历史")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.red.opacity(0.85))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .help("清空所有翻译历史记录")
                }
            } else {
                if manager.wantsKeyboardFocus {
                    Button {
                        manager.releaseKeyboardFocus(reactivateFrontmostApp: true)
                    } label: {
                        Text("完成输入")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.effectiveAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.effectiveAccent.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .help("结束输入并释放焦点（也可按 Esc）")
                }

                Button {
                    manager.pasteAndTranslate()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 10, weight: .medium))
                        Text("粘贴")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .help("粘贴剪贴板文字并立即翻译")

                if !manager.sourceText.isEmpty || !manager.translatedText.isEmpty {
                    Button {
                        manager.clearAll()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                    .help("清空")
                }
            }
        }
        .frame(height: 22)
    }

    private var sourcePane: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            manager.wantsKeyboardFocus ? Color.effectiveAccent.opacity(0.75) : Color.white.opacity(0.12),
                            lineWidth: manager.wantsKeyboardFocus ? 1.25 : 1
                        )
                )

            if manager.sourceText.isEmpty && !manager.isRecognizingOCR {
                Text("点击输入中/英文，或按 ⌥T 划词翻译…")
                    .font(.system(size: 12))
                    .foregroundStyle(.gray.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.top, 9)
                    .allowsHitTesting(false)
            }

            FocusableTranslationTextView(
                text: Binding(
                    get: { manager.sourceText },
                    set: { manager.handleUserTypedText($0) }
                ),
                onFocusChange: { focused in
                    manager.wantsKeyboardFocus = focused
                },
                onSubmit: {
                    manager.translateCurrentText()
                },
                onEscape: {
                    manager.releaseKeyboardFocus(reactivateFrontmostApp: true)
                }
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var outputPane: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )

            Group {
                if manager.isRecognizingOCR || manager.isTranslating {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(manager.isRecognizingOCR ? "正在识别图片文字…" : "翻译中…")
                            .font(.system(size: 12))
                            .foregroundStyle(.gray)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if engine == .appleNative && manager.applePackStatus == .needsDownload {
                    VStack(spacing: 6) {
                        Text("首次使用需下载苹果离线语言包")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                        Button {
                            manager.releaseKeyboardFocus()
                            DispatchQueue.main.async {
                                SettingsWindowController.shared.showWindow(tab: "Translation")
                            }
                        } label: {
                            Text("前往设置一键下载")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.effectiveAccent))
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(8)
                } else if let err = manager.errorMessage, !err.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(err)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                manager.releaseKeyboardFocus()
                                DispatchQueue.main.async {
                                    SettingsWindowController.shared.showWindow(tab: "Translation")
                                }
                            } label: {
                                Text("打开翻译设置")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.white.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(9)
                    }
                } else if manager.translatedText.isEmpty {
                    Text("译文将显示在这里")
                        .font(.system(size: 12))
                        .foregroundStyle(.gray.opacity(0.75))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.horizontal, 10)
                        .padding(.top, 9)
                } else {
                    ScrollView {
                        Text(manager.translatedText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.96))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.top, 8)
                            .padding(.bottom, 26)
                    }
                    .scrollIndicators(.never)
                }
            }

            if !manager.translatedText.isEmpty && !manager.isTranslating {
                HStack(spacing: 5) {
                    Button {
                        manager.toggleSpeakTranslation()
                    } label: {
                        Image(systemName: manager.isSpeaking ? "stop.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(manager.isSpeaking ? Color.effectiveAccent : .white.opacity(0.9))
                            .frame(width: 22, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(manager.isSpeaking ? "停止朗读" : "朗读译文")

                    Button {
                        performCopy()
                    } label: {
                        Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(copiedFeedback ? .green : .white.opacity(0.9))
                            .frame(width: 22, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("复制译文")
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.72))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7))
                )
                .padding(6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var historyPane: some View {
        Group {
            if manager.history.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("暂无翻译历史")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("翻译成功后会自动保留最近 20 条记录，点击任意一条即可回填查看")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
                        )
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(manager.history) { entry in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(entry.pairLabel)
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(Color.effectiveAccent)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.effectiveAccent.opacity(0.16)))

                                        Text(entry.sourceText.replacingOccurrences(of: "\n", with: " "))
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }

                                    Text(entry.translatedText.replacingOccurrences(of: "\n", with: " "))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.gray)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                HStack(spacing: 4) {
                                    Button {
                                        manager.copyText(entry.translatedText)
                                        copiedHistoryID = entry.id
                                        Task { @MainActor in
                                            try? await Task.sleep(for: .milliseconds(950))
                                            if copiedHistoryID == entry.id {
                                                copiedHistoryID = nil
                                            }
                                        }
                                    } label: {
                                        Image(systemName: copiedHistoryID == entry.id ? "checkmark" : "doc.on.doc")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(copiedHistoryID == entry.id ? .green : .white.opacity(0.85))
                                            .frame(width: 22, height: 22)
                                            .background(Circle().fill(Color.white.opacity(0.08)))
                                    }
                                    .buttonStyle(.plain)
                                    .help("复制译文")

                                    Button {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            manager.deleteHistoryItem(entry)
                                        }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.gray)
                                            .frame(width: 22, height: 22)
                                            .background(Circle().fill(Color.white.opacity(0.06)))
                                    }
                                    .buttonStyle(.plain)
                                    .help("删除此条历史")
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.8)
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .onTapGesture {
                                manager.applyHistoryItem(entry)
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    showHistory = false
                                }
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.never)
            }
        }
    }

    private func performCopy() {
        manager.copyTranslation()
        withAnimation(.easeInOut(duration: 0.15)) {
            copiedFeedback = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1100))
            withAnimation(.easeInOut(duration: 0.2)) {
                copiedFeedback = false
            }
        }
    }
}

// MARK: - AppKit Focusable NSTextView for Non-Activating Notch Panel

private struct FocusableTranslationTextView: NSViewRepresentable {
    @Binding var text: String
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NotchInputTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.font = NSFont.systemFont(ofSize: 12.5)
        textView.textContainerInset = NSSize(width: 2, height: 3)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        textView.onRequestFocus = {
            onFocusChange(true)
        }
        textView.onLoseFocus = {
            onFocusChange(false)
        }
        textView.onCommandReturn = {
            onSubmit()
        }
        textView.onEscapePressed = {
            onEscape()
        }

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NotchInputTextView else { return }
        // Avoid fighting Chinese IME marked text composition
        if !textView.hasMarkedText() && textView.string != text {
            textView.string = text
        }
        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: FocusableTranslationTextView

        init(_ parent: FocusableTranslationTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            if tv.hasMarkedText() { return }
            let value = tv.string
            if parent.text != value {
                parent.text = value
            }
        }
    }

    final class NotchInputTextView: NSTextView {
        var onRequestFocus: (() -> Void)?
        var onLoseFocus: (() -> Void)?
        var onCommandReturn: (() -> Void)?
        var onEscapePressed: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func mouseDown(with event: NSEvent) {
            onRequestFocus?()
            if let window = self.window {
                window.makeKey()
                window.makeFirstResponder(self)
            }
            super.mouseDown(with: event)
        }

        override func becomeFirstResponder() -> Bool {
            onRequestFocus?()
            return super.becomeFirstResponder()
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            onLoseFocus?()
            return result
        }

        override func keyDown(with event: NSEvent) {
            // Escape key (keyCode 53) ends typing and returns focus
            if event.keyCode == 53 && !hasMarkedText() {
                window?.makeFirstResponder(nil)
                onEscapePressed?()
                return
            }
            // Cmd + Return triggers immediate translation
            if event.keyCode == 36 && event.modifierFlags.contains(.command) {
                onCommandReturn?()
                return
            }
            super.keyDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.contains(.command),
                  let chars = event.charactersIgnoringModifiers?.lowercased() else {
                return super.performKeyEquivalent(with: event)
            }
            switch chars {
            case "v":
                paste(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "x":
                cut(nil)
                return true
            case "a":
                selectAll(nil)
                return true
            case "z":
                if event.modifierFlags.contains(.shift) {
                    undoManager?.redo()
                } else {
                    undoManager?.undo()
                }
                return true
            default:
                return super.performKeyEquivalent(with: event)
            }
        }
    }
}

// MARK: - Apple Native Translation Modifiers (macOS 15+ safe)

struct AppleTranslationNotchModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            content.modifier(AppleTranslationNotchModifier15())
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(Translation)
@available(macOS 15.0, *)
private struct AppleTranslationNotchModifier15: ViewModifier {
    @ObservedObject var bridge = AppleTranslationSessionBridge.shared

    func body(content: Content) -> some View {
        content
            .translationTask(bridge.notchConfiguration) { session in
                await TranslationManager.shared.performAppleTranslation(session: session)
            }
    }
}

struct AppleTranslationSettingsDownloadModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.modifier(AppleTranslationSettingsDownloadModifier15())
        } else {
            content
        }
    }
}

@available(macOS 15.0, *)
private struct AppleTranslationSettingsDownloadModifier15: ViewModifier {
    @ObservedObject var bridge = AppleTranslationSessionBridge.shared

    func body(content: Content) -> some View {
        content
            .translationTask(bridge.settingsDownloadConfiguration) { session in
                await TranslationManager.shared.performSettingsLanguageDownload(session: session)
            }
    }
}
#else
struct AppleTranslationSettingsDownloadModifier: ViewModifier {
    func body(content: Content) -> some View { content }
}
#endif

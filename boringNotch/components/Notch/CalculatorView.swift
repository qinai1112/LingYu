//
//  CalculatorView.swift
//  boringNotch
//
//  Sixth notch tab: instant math evaluator, unit converter, live currency converter,
//  radix converter, and word counter with one-click copy and recent history.
//

import AppKit
import SwiftUI

struct CalculatorView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = CalculatorManager.shared
    @ObservedObject var timerManager = TimerManager.shared

    @State private var copiedMain: Bool = false
    @State private var copiedSecondaryID: UUID? = nil
    @State private var copiedHistoryID: UUID? = nil
    @Namespace private var subTabNamespace
    @Namespace private var timerModeNamespace

    private let quickSamples: [(label: String, expr: String)] = [
        ("打折", "2999 - 15%"),
        ("汇率", "100 usd"),
        ("宽带", "1000 mbps"),
        ("屏幕", "27 英寸")
    ]

    var body: some View {
        VStack(spacing: 6) {
            topBar

            switch manager.activeSubTab {
            case .calculate:
                HStack(spacing: 8) {
                    inputPane
                    resultPane
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            case .history:
                historyPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            case .timer:
                TimerContentView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear {
            manager.releaseKeyboardFocus()
            timerManager.releaseKeyboardFocus()
        }
    }

    // MARK: - Top Bar (Permanent Segmented Switcher: 计算 | 历史 | 计时器)

    private var topBar: some View {
        HStack(spacing: 6) {
            // Permanent 3-way sub-tab switcher (never hidden)
            HStack(spacing: 2) {
                ForEach(CalculatorSubTab.allCases, id: \.self) { subTab in
                    let isSelected = (manager.activeSubTab == subTab)
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            manager.activeSubTab = subTab
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: subTab.icon)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(subTab == .history && !manager.history.isEmpty ? "历史 \(manager.history.count)" : subTab.title)
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                            if subTab == .timer && timerManager.hasActiveTimer {
                                Circle()
                                    .fill(timerManager.tabIndicatorColor)
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.65))
                        .padding(.horizontal, 8)
                        .frame(height: 20)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.white.opacity(0.18))
                                    .matchedGeometryEffect(id: "calcSubTabPill", in: subTabNamespace)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Capsule().fill(Color.white.opacity(0.08)))

            // Contextual middle / right controls per sub-tab
            switch manager.activeSubTab {
            case .calculate:
                if manager.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(spacing: 4) {
                        ForEach(quickSamples, id: \.expr) { sample in
                            Button {
                                manager.inputText = sample.expr
                            } label: {
                                Text(sample.label)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.gray)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(Color.white.opacity(0.06)))
                            }
                            .buttonStyle(.plain)
                            .help("试试：\(sample.expr)")
                        }
                    }
                } else if let cat = manager.output?.category {
                    HStack(spacing: 3.5) {
                        Image(systemName: categoryIcon)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.effectiveAccent)
                        Text(cat)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
                }

                Spacer(minLength: 4)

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

                if manager.output?.isCurrency == true {
                    Button {
                        Task {
                            await manager.refreshRatesIfStale(force: true)
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(manager.isRefreshingRates ? Color.effectiveAccent : .gray)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.isRefreshingRates)
                    .help("刷新实时汇率")
                }

                Button {
                    manager.pasteAndCalculate()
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
                .help("粘贴剪贴板内容并立即计算或统计字数")

                if !manager.inputText.isEmpty {
                    Button {
                        manager.clearInput()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                    .help("清空")
                }

            case .history:
                Spacer(minLength: 4)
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
                    .help("清空全部计算历史")
                }

            case .timer:
                Spacer(minLength: 4)

                // If the OTHER timer mode is also active in background, show a live jump badge
                if timerManager.hasBothActive {
                    let otherMode: LingYuTimerMode = (timerManager.activeMode == .countdown) ? .stopwatch : .countdown
                    TimelineView(.animation(minimumInterval: 0.5, paused: !timerManager.hasRunningTimer)) { timeline in
                        let otherText = otherMode == .countdown
                            ? (timerManager.isCountdownCompleted ? "时间到" : TimerManager.formatCountdown(timerManager.countdownRemaining(at: timeline.date)))
                            : TimerManager.formatStopwatch(timerManager.stopwatchElapsed(at: timeline.date), includeCentiseconds: false)
                        let otherColor = timerManager.semanticAccentColor(for: otherMode, at: timeline.date)
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                timerManager.activeMode = otherMode
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(otherColor)
                                    .frame(width: 5, height: 5)
                                Text("\(otherMode.title) \(otherText)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(Capsule().fill(otherColor.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                        .help("点击切换到后台运行中的\(otherMode.title)")
                    }
                }

                // Sliding [ 倒计时 | 秒表 ] mode pill
                HStack(spacing: 2) {
                    ForEach(LingYuTimerMode.allCases, id: \.self) { mode in
                        let selected = (timerManager.activeMode == mode)
                        let modeActive = (mode == .countdown) ? timerManager.isCountdownActive : timerManager.isStopwatchActive
                        Button {
                            timerManager.releaseKeyboardFocus()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                timerManager.activeMode = mode
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: mode == .countdown ? "timer" : "stopwatch")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text(mode.title)
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                if modeActive && !selected {
                                    Circle()
                                        .fill(timerManager.semanticAccentColor(for: mode))
                                        .frame(width: 4.5, height: 4.5)
                                }
                            }
                            .foregroundStyle(selected ? .white : .white.opacity(0.65))
                            .padding(.horizontal, 8)
                            .frame(height: 20)
                            .background {
                                if selected {
                                    Capsule()
                                        .fill(Color.white.opacity(0.18))
                                        .matchedGeometryEffect(id: "timerModePill", in: timerModeNamespace)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }
        }
        .frame(height: 24)
    }

    private var categoryIcon: String {
        guard let cat = manager.output?.category else { return "plus.forwardslash.minus" }
        switch cat {
        case "汇率换算": return "yensign.circle"
        case "网速换算": return "speedometer"
        case "存储换算": return "internaldrive"
        case "温度换算": return "thermometer.medium"
        case "进制转换": return "number"
        case "字数统计": return "character.cursor.ibeam"
        default: return "plus.forwardslash.minus"
        }
    }

    // MARK: - Left Input Pane

    private var inputPane: some View {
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

            if manager.inputText.isEmpty {
                Text("输入算式或换算，如 1280*0.85、100 usd、1000 mbps、27 英寸…")
                    .font(.system(size: 12))
                    .foregroundStyle(.gray.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.top, 9)
                    .allowsHitTesting(false)
            }

            FocusableCalculatorTextView(
                text: Binding(
                    get: { manager.inputText },
                    set: { manager.handleUserTypedText($0) }
                ),
                onFocusChange: { focused in
                    manager.wantsKeyboardFocus = focused
                },
                onSubmit: {
                    performCopyPrimary()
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

    // MARK: - Right Result Pane

    private var resultPane: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(copiedMain ? Color.green.opacity(0.75) : Color.white.opacity(0.12), lineWidth: copiedMain ? 1.25 : 1)
                )

            if let err = manager.errorHint {
                Text(err)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let out = manager.output {
                VStack(alignment: .leading, spacing: 5) {
                    // Main clickable result
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(out.primaryDisplay)
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .foregroundStyle(copiedMain ? .green : .white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)

                        if copiedMain {
                            Text("已复制")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        performCopyPrimary()
                    }
                    .help("点击一键复制结果")

                    if let note = out.detailNote {
                        Text(note)
                            .font(.system(size: 10))
                            .foregroundStyle(.gray)
                            .lineLimit(1)
                    }

                    if !out.secondaries.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 5) {
                                ForEach(out.secondaries) { sec in
                                    let isCopied = (copiedSecondaryID == sec.id)
                                    Button {
                                        manager.copyText(sec.copyValue)
                                        manager.recordCurrentToHistory()
                                        copiedSecondaryID = sec.id
                                        Task { @MainActor in
                                            try? await Task.sleep(for: .milliseconds(950))
                                            if copiedSecondaryID == sec.id {
                                                copiedSecondaryID = nil
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 3) {
                                            Text(sec.label)
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(.gray)
                                            Text(isCopied ? "已复制" : sec.value)
                                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                                .foregroundStyle(isCopied ? .green : .white.opacity(0.9))
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            Capsule()
                                                .fill(Color.white.opacity(0.08))
                                                .overlay(
                                                    Capsule().strokeBorder(isCopied ? Color.green.opacity(0.7) : Color.white.opacity(0.12), lineWidth: 0.7)
                                                )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .help("点击复制：\(sec.copyValue)")
                                }
                            }
                        }
                        .scrollIndicators(.never)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 6)

                // Quick copy pill in bottom-right
                HStack(spacing: 4) {
                    Button {
                        performCopyEquation()
                    } label: {
                        Image(systemName: "equal.square")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 22, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("复制完整式子（算式 = 结果）")

                    Button {
                        performCopyPrimary()
                    } label: {
                        Image(systemName: copiedMain ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(copiedMain ? .green : .white.opacity(0.9))
                            .frame(width: 22, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("复制结果（⌘↵）")
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.72))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7))
                )
                .padding(6)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("结果将实时显示在这里")
                        .font(.system(size: 12))
                        .foregroundStyle(.gray.opacity(0.8))
                    Text("支持：四则/打折 · 汇率 · 存储/网速 · 长度/重量/温度/时间 · 进制 · 字数统计")
                        .font(.system(size: 10))
                        .foregroundStyle(.gray.opacity(0.6))
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 10)
                .padding(.top, 9)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - History Pane

    private var historyPane: some View {
        Group {
            if manager.history.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("暂无计算历史")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("点击复制结果或按 ⌘↵ 时会自动记录最近 15 条算式")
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
                                Text(entry.category)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.effectiveAccent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color.effectiveAccent.opacity(0.16)))

                                Text(entry.expression)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                Text("=")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.gray)

                                Text(entry.result)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)

                                Spacer()

                                Button {
                                    manager.copyText(entry.result)
                                    copiedHistoryID = entry.id
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .milliseconds(900))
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
                                .help("复制结果")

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
                                .help("删除此条")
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
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                    manager.activeSubTab = .calculate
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

    private func performCopyPrimary() {
        manager.copyPrimaryResult(saveToHistory: true)
        triggerCopiedFlash()
    }

    private func performCopyEquation() {
        manager.copyFullEquation()
        triggerCopiedFlash()
    }

    private func triggerCopiedFlash() {
        withAnimation(.easeInOut(duration: 0.14)) {
            copiedMain = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(950))
            withAnimation(.easeInOut(duration: 0.18)) {
                copiedMain = false
            }
        }
    }
}

// MARK: - AppKit Focusable NSTextView for Calculator Input

private struct FocusableCalculatorTextView: NSViewRepresentable {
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

        let textView = CalcInputTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.font = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .medium)
        textView.textContainerInset = NSSize(width: 2, height: 3)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? CalcInputTextView else { return }
        if !textView.hasMarkedText() && textView.string != text {
            textView.string = text
        }
        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: FocusableCalculatorTextView

        init(_ parent: FocusableCalculatorTextView) {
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

    final class CalcInputTextView: NSTextView {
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
            if event.keyCode == 53 && !hasMarkedText() {
                window?.makeFirstResponder(nil)
                onEscapePressed?()
                return
            }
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

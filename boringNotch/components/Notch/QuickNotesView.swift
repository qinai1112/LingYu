//
//  QuickNotesView.swift
//  boringNotch
//
//  Phase 4: Ultra-clean Quick Notes panel embedded as sub-tab inside ClipboardView.
//  - Instant typing with full Chinese IME support (non-activating panel focus activation)
//  - Quick reminder presets (+15m / +1h / Today HH:mm), pin, 1-click copy, complete, cleanup
//

import AppKit
import SwiftUI

private enum QuickReminderPreset: String, CaseIterable {
    case none = "无提醒"
    case min15 = "+15m"
    case hour1 = "+1h"
    case hour2 = "+2h"
    case tonight = "今晚20点"

    func targetDate(from now: Date = Date()) -> Date? {
        switch self {
        case .none:
            return nil
        case .min15:
            return now.addingTimeInterval(15 * 60)
        case .hour1:
            return now.addingTimeInterval(60 * 60)
        case .hour2:
            return now.addingTimeInterval(120 * 60)
        case .tonight:
            let cal = Calendar.current
            var comps = cal.dateComponents([.year, .month, .day], from: now)
            comps.hour = 20
            comps.minute = 0
            comps.second = 0
            if let candidate = cal.date(from: comps), candidate > now.addingTimeInterval(60) {
                return candidate
            }
            return now.addingTimeInterval(180 * 60)
        }
    }
}

struct QuickNotesPanelView: View {
    @ObservedObject var manager = QuickNotesManager.shared
    @State private var draftText: String = ""
    @State private var selectedReminder: QuickReminderPreset = .none
    @State private var isInputFocused: Bool = false

    var body: some View {
        VStack(spacing: 7) {
            inputComposer

            if manager.sortedNotes.isEmpty {
                emptyState
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(manager.sortedNotes) { note in
                            QuickNoteCardView(note: note)
                                .transition(.scale(scale: 0.90).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if manager.wantsKeyboardFocus {
                activateAndFocusInput()
            }
        }
        .onChange(of: manager.focusInputTrigger) { _, _ in
            activateAndFocusInput()
        }
        .onDisappear {
            isInputFocused = false
            manager.releaseKeyboardFocus()
        }
    }

    private func activateAndFocusInput() {
        manager.acquireKeyboardFocus()
        isInputFocused = true
    }

    private func submitDraft() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
            manager.addNote(text: trimmed, reminderAt: selectedReminder.targetDate())
            draftText = ""
            selectedReminder = .none
        }
    }

    private var inputComposer: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.effectiveAccent.opacity(0.9))

                QuickNoteFocusableField(
                    text: $draftText,
                    placeholder: "随手记一点想法或待办… 回车立即保存",
                    focusTrigger: manager.focusInputTrigger,
                    onFocusChange: { focused in
                        isInputFocused = focused
                        if focused {
                            manager.wantsKeyboardFocus = true
                        } else if manager.wantsKeyboardFocus {
                            manager.wantsKeyboardFocus = false
                        }
                    },
                    onSubmit: submitDraft,
                    onEscape: {
                        isInputFocused = false
                        manager.releaseKeyboardFocus(reactivateFrontmostApp: true)
                    }
                )
                .frame(height: 18)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isInputFocused ? Color.cyan.opacity(0.65) : Color.white.opacity(0.12), lineWidth: 1)
                    )
            )
            .onTapGesture {
                activateAndFocusInput()
                manager.focusInputTrigger &+= 1
            }

            // Quick reminder preset picker
            Menu {
                ForEach(QuickReminderPreset.allCases, id: \.self) { preset in
                    Button {
                        selectedReminder = preset
                    } label: {
                        HStack {
                            Text(preset.rawValue)
                            if selectedReminder == preset {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: selectedReminder == .none ? "bell" : "bell.badge.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(selectedReminder == .none ? "提醒" : selectedReminder.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(selectedReminder == .none ? .white.opacity(0.75) : Color.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(selectedReminder == .none ? Color.white.opacity(0.08) : Color.orange.opacity(0.18))
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("给这条速记设置到期提醒胶囊")

            Button {
                submitDraft()
            } label: {
                Text("记录")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.white.opacity(0.28) : Color.cyan))
            }
            .buttonStyle(.plain)
            .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 4) {
            Image(systemName: "note.text")
                .font(.system(size: 19, weight: .light))
                .foregroundStyle(.white.opacity(0.72))
            Text("还没有速记便签")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.84))
            Text("上方直接打字回车即存 · 可设 +15m / +1h 到期提醒胶囊 · 剪贴板记录也可一键转存")
                .font(.system(size: 10))
                .foregroundStyle(.gray)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.03))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                )
        )
    }
}

private struct QuickNoteCardView: View {
    let note: QuickNoteItem
    @ObservedObject var manager = QuickNotesManager.shared
    @State private var isHovering = false
    @State private var copied = false

    private static let todayTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    private static let fullDateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "M/d HH:mm"
        return df
    }()

    private var reminderBadgeText: String? {
        guard !note.isCompleted, let due = note.reminderAt else { return nil }
        let df = Calendar.current.isDateInToday(due) ? Self.todayTimeFormatter : Self.fullDateTimeFormatter
        return df.string(from: due)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        manager.toggleCompleted(id: note.id)
                    }
                } label: {
                    Image(systemName: note.isCompleted ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(note.isCompleted ? Color.green : Color.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .help(note.isCompleted ? "标记未完成" : "勾选完成")

                if note.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.yellow)
                }

                if let badge = reminderBadgeText {
                    HStack(spacing: 2) {
                        Image(systemName: "bell.fill")
                            .font(.system(size: 8))
                        Text(badge)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(note.reminderFired ? Color.red : Color.orange)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill((note.reminderFired ? Color.red : Color.orange).opacity(0.18)))
                }

                Spacer(minLength: 2)

                if isHovering {
                    HStack(spacing: 4) {
                        Button {
                            manager.togglePin(id: note.id)
                        } label: {
                            Image(systemName: note.isPinned ? "pin.slash" : "pin")
                                .font(.system(size: 9.5))
                                .foregroundStyle(note.isPinned ? .yellow : .white.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                        .help(note.isPinned ? "取消置顶" : "置顶便签")

                        Menu {
                            Button("+15 分钟提醒") { manager.setReminder(id: note.id, at: Date().addingTimeInterval(15 * 60)) }
                            Button("+1 小时提醒") { manager.setReminder(id: note.id, at: Date().addingTimeInterval(60 * 60)) }
                            Button("+2 小时提醒") { manager.setReminder(id: note.id, at: Date().addingTimeInterval(120 * 60)) }
                            if note.reminderAt != nil {
                                Divider()
                                Button("取消提醒", role: .destructive) { manager.setReminder(id: note.id, at: nil) }
                            }
                        } label: {
                            Image(systemName: "bell")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.orange.opacity(0.9))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()

                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                manager.deleteNote(id: note.id)
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Text(note.text)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(note.isCompleted ? Color.white.opacity(0.40) : Color.white.opacity(0.92))
                .strikethrough(note.isCompleted, color: .white.opacity(0.45))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack {
                Text(copied ? "已复制 ✓" : "点击复制")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(copied ? Color.green : Color.white.opacity(0.38))
                Spacer()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(width: 170, height: 84, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.white.opacity(note.isCompleted ? 0.03 : 0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            copied ? Color.green.opacity(0.75) : (note.isPinned ? Color.yellow.opacity(0.38) : Color.white.opacity(isHovering ? 0.28 : 0.10)),
                            lineWidth: 1
                        )
                )
        )
        .preciseHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovering = hovering
            }
        }
        .onTapGesture {
            manager.copyNote(id: note.id)
            withAnimation(.easeInOut(duration: 0.15)) { copied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                withAnimation(.easeInOut(duration: 0.15)) { copied = false }
            }
        }
    }
}

// MARK: - AppKit Single-Line TextField with Non-Activating Panel Focus & Chinese IME Support

private struct QuickNoteFocusableField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusTrigger: Int
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> QuickNoteNSTextField {
        let field = QuickNoteNSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.focusRingType = .none
        field.textColor = .white
        field.font = NSFont.systemFont(ofSize: 11.5)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.38),
                .font: NSFont.systemFont(ofSize: 11.5)
            ]
        )
        field.stringValue = text
        field.onRequestFocus = { onFocusChange(true) }
        return field
    }

    func updateNSView(_ nsView: QuickNoteNSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.onRequestFocus = { onFocusChange(true) }

        let editor = nsView.currentEditor() as? NSTextView
        let isComposing = editor?.hasMarkedText() ?? false
        if !isComposing && nsView.stringValue != text {
            nsView.stringValue = text
        }

        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                nsView.focusNow()
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickNoteFocusableField
        var lastFocusTrigger: Int = -1

        init(_ parent: QuickNoteFocusableField) {
            self.parent = parent
            self.lastFocusTrigger = parent.focusTrigger
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if let tv = field.currentEditor() as? NSTextView, tv.hasMarkedText() {
                return
            }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if textView.hasMarkedText() { return false }
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            return false
        }
    }

    final class QuickNoteNSTextField: NSTextField {
        var onRequestFocus: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }

        func focusNow() {
            QuickNotesManager.shared.acquireKeyboardFocus()
            onRequestFocus?()
            if let window = self.window {
                window.makeKey()
                window.makeFirstResponder(self)
                if let editor = currentEditor() as? NSTextView {
                    editor.insertionPointColor = .white
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            QuickNotesManager.shared.acquireKeyboardFocus()
            onRequestFocus?()
            if let window = self.window {
                window.makeKey()
                window.makeFirstResponder(self)
            }
            super.mouseDown(with: event)
            if let editor = currentEditor() as? NSTextView {
                editor.insertionPointColor = .white
            }
        }
    }
}

import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 6. Home Multi-Page Tactile Sticky Notes Card (Nook X 4-Dot Page Switcher)

struct HomeQuickNotesWidgetCard: View {
    @ObservedObject private var manager = QuickNotesManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var draftText: String = ""
    @State private var isFocused: Bool = false
    @State private var localFocusTrigger: Int = 0
    @State private var selectedPage: Int = 0 // 0..<min(4, activeNotes.count) = exact 1:1 note pages

    private func submit() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            manager.addNote(text: trimmed, reminderAt: nil)
            draftText = ""
            selectedPage = 0
        }
    }

    var body: some View {
        let activeNotes = manager.notes.filter { !$0.isCompleted }
        let visibleNotes = Array(activeNotes.prefix(4))
        let clampedPage = visibleNotes.isEmpty ? 0 : min(selectedPage, visibleNotes.count - 1)
        let showPaginationDots = visibleNotes.count >= 2

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.12, blue: 0.09).opacity(0.95),
                    Color(red: 0.08, green: 0.07, blue: 0.06).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                        Text("随手便签")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.90))
                        if !activeNotes.isEmpty {
                            Text("\(activeNotes.count)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.16)))
                        }
                        Spacer(minLength: 0)
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                manager.activeClipboardSubTab = .notes
                                coordinator.currentView = .clipboard
                            }
                        } label: {
                            Text("全部")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.58))
                        }
                        .buttonStyle(.plain)
                    }

                    // Always-available inline IME composer at top
                    HStack(spacing: 4) {
                        QuickNoteFocusableField(
                            text: $draftText,
                            placeholder: "随手记… 回车保存",
                            focusTrigger: localFocusTrigger,
                            onFocusChange: { focused in
                                isFocused = focused
                                manager.wantsKeyboardFocus = focused
                            },
                            onSubmit: submit,
                            onEscape: {
                                isFocused = false
                                manager.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            }
                        )
                        .frame(height: 16)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.black.opacity(0.38))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(isFocused ? Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.75) : Color.white.opacity(0.12), lineWidth: 0.9)
                            )
                    )
                    .onTapGesture {
                        manager.acquireKeyboardFocus()
                        isFocused = true
                        localFocusTrigger &+= 1
                    }

                    if visibleNotes.isEmpty {
                        Text("支持中文输入，回车即存 · 随时速记待办与灵感")
                            .font(.system(size: expandedSize == .standard ? 9.5 : (expandedSize == .large ? 10.5 : 11.5)))
                            .foregroundStyle(.white.opacity(0.42))
                            .lineSpacing(2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    } else {
                        let focusedNote = visibleNotes[clampedPage]
                        let pillFont: CGFloat = expandedSize == .standard ? 9 : (expandedSize == .large ? 10 : 11)
                        VStack(alignment: .leading, spacing: 5) {
                            noteRow(focusedNote)

                            Spacer(minLength: 4)

                            HStack(spacing: 6) {
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(focusedNote.text, forType: .string)
                                    ActionFeedbackCenter.shared.reportSuccess(id: "home.note.copy", title: "已复制便签内容")
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                        .font(.system(size: pillFont, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.72))
                                        .padding(.horizontal, expandedSize == .standard ? 6.5 : 8)
                                        .padding(.vertical, expandedSize == .standard ? 2.5 : 3.5)
                                        .background(Capsule().fill(Color.white.opacity(0.09)))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        manager.toggleCompleted(id: focusedNote.id)
                                        selectedPage = max(0, min(clampedPage, visibleNotes.count - 2))
                                    }
                                } label: {
                                    Label("完成", systemImage: "checkmark")
                                        .font(.system(size: pillFont, weight: .medium))
                                        .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                                        .padding(.horizontal, expandedSize == .standard ? 6.5 : 8)
                                        .padding(.vertical, expandedSize == .standard ? 2.5 : 3.5)
                                        .background(Capsule().fill(Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.15)))
                                }
                                .buttonStyle(.plain)

                                Spacer(minLength: 0)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                // Exact 1:1 note pagination dots — only shown when >= 2 notes exist (never an extra dot, never shown when empty)
                if showPaginationDots {
                    VStack(spacing: 6) {
                        ForEach(0..<visibleNotes.count, id: \.self) { idx in
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    selectedPage = idx
                                }
                            } label: {
                                Circle()
                                    .fill(clampedPage == idx ? Color(red: 0.99, green: 0.76, blue: 0.30) : Color.white.opacity(0.24))
                                    .frame(width: clampedPage == idx ? 7 : 5, height: clampedPage == idx ? 7 : 5)
                                    .shadow(color: clampedPage == idx ? Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.7) : .clear, radius: 4)
                            }
                            .buttonStyle(.plain)
                            .help("第 \(idx + 1) 条便签")
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 4)
                    .background(Capsule().fill(Color.black.opacity(0.32)))
                }
            }
            .padding(11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.13),
                    lineWidth: 0.95
                )
        )
    }

    private func noteRow(_ note: QuickNoteItem) -> some View {
        let noteFont: CGFloat = expandedSize == .standard ? 10.5 : (expandedSize == .large ? 11.8 : 13)
        let maxLines: Int = expandedSize == .standard ? 2 : (expandedSize == .large ? 3 : 4)
        return HStack(alignment: .top, spacing: 5.5) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    manager.toggleCompleted(id: note.id)
                }
            } label: {
                Image(systemName: "circle")
                    .font(.system(size: expandedSize == .standard ? 9.5 : 10.5, weight: .medium))
                    .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.85))
                    .padding(.top, 2)
            }
            .buttonStyle(.plain)

            Text(note.text)
                .font(.system(size: noteFont, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(maxLines)
                .lineSpacing(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(note.text, forType: .string)
            ActionFeedbackCenter.shared.reportSuccess(id: "home.note.copy", title: "已复制便签内容")
        }
    }
}

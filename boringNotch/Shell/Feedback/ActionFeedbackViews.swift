import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Compact Inline Feedback Pill (Zero Notch Height Change)

struct FeedbackHitRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NotchCardExclusionView { NotchCardExclusionView() }
    func updateNSView(_ view: NotchCardExclusionView, context: Context) {}
}

struct ActionFeedbackInlineBanner: View {
    @ObservedObject var center = ActionFeedbackCenter.shared

    var body: some View {
        if let item = center.activeBanner {
            let tint: Color = {
                switch item.kind {
                case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
                case .undoable: return Color(red: 0.96, green: 0.65, blue: 0.14)
                case .success: return Color(red: 0.18, green: 0.80, blue: 0.44)
                case .progress: return Color.cyan
                }
            }()
            let symbol: String = {
                switch item.kind {
                case .error: return "exclamationmark.triangle.fill"
                case .undoable: return "arrow.uturn.backward.circle.fill"
                case .success: return "checkmark.circle.fill"
                case .progress: return "arrow.up.right.circle.fill"
                }
            }()

            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)

                Text(item.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let prog = item.progress, item.kind == .progress {
                    Text("\(Int(round(prog * 100)))%")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(tint)
                        .fixedSize()
                }

                Spacer(minLength: 4)

                if let primary = item.primaryAction {
                    Button {
                        center.invokeAction(primary, for: item.id)
                    } label: {
                        if let uid = item.undoOperationId {
                            TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                                let rem = SafeFileUndoManager.shared.operation(id: uid)?.remainingSeconds ?? 0
                                Text(rem > 0 ? "\(primary.label) \(rem)s" : "已过期")
                                    .font(.system(size: 10, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 8)
                                    .frame(height: 18)
                                    .background(Capsule().fill(tint))
                            }
                        } else {
                            Text(primary.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8)
                                .frame(height: 18)
                                .background(Capsule().fill(tint))
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(item.isExecutingAction)
                    .accessibilityLabel(primary.accessibilityLabel)
                }

                if let secondary = item.secondaryAction {
                    Button {
                        center.invokeAction(secondary, for: item.id)
                    } label: {
                        Text(secondary.label)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 7)
                            .frame(height: 18)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .disabled(item.isExecutingAction)
                    .accessibilityLabel(secondary.accessibilityLabel)
                }

                if center.recentHistory.count > 1 {
                    ActionFeedbackHistoryButton(compact: true)
                }

                Button {
                    center.userDismiss(id: item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.96))
                    .overlay(
                        Capsule()
                            .strokeBorder(tint.opacity(0.38), lineWidth: 0.8)
                    )
            )
            .background(FeedbackHitRegion())
            .contentShape(Rectangle())
            .onHover { hovering in
                center.setBannerHovered(hovering, id: item.id)
            }
            .onDisappear { center.setBannerHovered(false, id: item.id) }
            .id(item.id)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

// MARK: - Recent Action History Trigger & Popover

struct ActionFeedbackHistoryButton: View {
    @ObservedObject var center = ActionFeedbackCenter.shared
    var compact: Bool = false
    @State private var isPresented: Bool = false

    private var hasActiveUndo: Bool {
        center.recentHistory.contains { entry in
            guard let uid = entry.undoOperationId else { return false }
            return SafeFileUndoManager.shared.operation(id: uid) != nil
        }
    }

    var body: some View {
        if !center.recentHistory.isEmpty {
            Button {
                isPresented.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: hasActiveUndo ? "arrow.uturn.backward.circle.fill" : "clock.arrow.circlepath")
                        .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
                        .foregroundStyle(hasActiveUndo ? Color(red: 0.96, green: 0.65, blue: 0.14) : .white.opacity(0.75))
                    if !compact {
                        Text(hasActiveUndo ? "可撤销" : "记录")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(hasActiveUndo ? Color(red: 0.96, green: 0.65, blue: 0.14) : .white.opacity(0.8))
                    }
                }
                .padding(.horizontal, compact ? 4 : 7)
                .padding(.vertical, compact ? 2 : 3)
                .background(
                    Capsule()
                        .fill(hasActiveUndo ? Color.orange.opacity(0.16) : Color.white.opacity(compact ? 0.08 : 0.10))
                )
            }
            .buttonStyle(.plain)
            .help("查看近期操作记录与可撤销项（最近 20 条）")
            .accessibilityLabel("查看近期操作记录")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                ActionFeedbackHistoryPopoverView()
                    .onAppear {
                        NotchInteractionCoordinator.shared.setLock(.popover, active: true)
                    }
                    .onDisappear {
                        NotchInteractionCoordinator.shared.setLock(.popover, active: false)
                    }
            }
        }
    }
}

struct ActionFeedbackHistoryPopoverView: View {
    @ObservedObject var center = ActionFeedbackCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("近期操作记录")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("\(center.recentHistory.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                Spacer()
                if !center.recentHistory.isEmpty {
                    Button("清理已过期") {
                        center.clearHistory()
                    }
                    .font(.system(size: 10.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            if center.recentHistory.isEmpty {
                Text("本次运行尚无操作记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(center.recentHistory) { item in
                            historyRow(item)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
        .frame(width: 310)
    }

    @ViewBuilder
    private func historyRow(_ item: ActionFeedbackItem) -> some View {
        let tint: Color = {
            switch item.kind {
            case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
            case .undoable: return Color(red: 0.96, green: 0.65, blue: 0.14)
            case .success: return Color(red: 0.18, green: 0.80, blue: 0.44)
            case .progress: return Color.cyan
            }
        }()
        let activeUndoOp = item.undoOperationId.flatMap { SafeFileUndoManager.shared.operation(id: $0) }
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = item.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            if let uid = item.undoOperationId, activeUndoOp != nil, let primary = item.primaryAction {
                Button {
                    center.invokeAction(primary, for: item.id)
                } label: {
                    TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                        let rem = SafeFileUndoManager.shared.operation(id: uid)?.remainingSeconds ?? 0
                        Text(rem > 0 ? "撤销 \(rem)s" : "已过期")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(rem > 0 ? .black : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(rem > 0 ? tint : Color.primary.opacity(0.08)))
                    }
                }
                .buttonStyle(.plain)
            } else if let primary = item.primaryAction, item.undoOperationId == nil {
                Button {
                    center.invokeAction(primary, for: item.id)
                } label: {
                    Text(primary.label)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
    }
}

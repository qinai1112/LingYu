import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Nook X Inspired Home Horizontal Widget Dock & In-Island Edit Mode

enum HomeDockWidgetKind: String, CaseIterable, Identifiable {
    case player
    case lyrics
    case ai
    case launcher
    case clock
    case notes
    case pomodoro
    case system
    case shortcuts

    var id: String { rawValue }

    var title: String {
        switch self {
        case .player: return "磁带播放"
        case .lyrics: return "景深歌词"
        case .ai: return "AI 额度"
        case .launcher: return "快捷启动"
        case .clock: return "星辰时钟"
        case .notes: return "随手便签"
        case .pomodoro: return "番茄专注"
        case .system: return "系统脉搏"
        case .shortcuts: return "灵屿快键"
        }
    }

    var icon: String {
        switch self {
        case .player: return "music.note"
        case .lyrics: return "quote.bubble"
        case .ai: return "gauge.with.dots.needle.67percent"
        case .launcher: return "square.grid.2x2.fill"
        case .clock: return "clock"
        case .notes: return "square.and.pencil"
        case .pomodoro: return "timer"
        case .system: return "cpu"
        case .shortcuts: return "bolt.fill"
        }
    }

    var cardWidth: CGFloat {
        switch self {
        case .player: return 206
        case .lyrics: return 186
        case .ai: return 192
        case .launcher: return 168
        case .clock: return 198
        case .notes: return 198
        case .pomodoro: return 152
        case .system: return 158
        case .shortcuts: return 164
        }
    }
}

struct HomeWidgetEditOverlay: View {
    let title: String
    let canMoveLeft: Bool
    let canMoveRight: Bool
    let canHide: Bool
    let onMoveLeft: () -> Void
    let onMoveRight: () -> Void
    let onHide: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                        .strokeBorder(
                            Color.cyan.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])
                        )
                )

            HStack(spacing: 4) {
                Button(action: onMoveLeft) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(canMoveLeft ? 0.16 : 0.05)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(canMoveLeft ? 0.95 : 0.32))
                .disabled(!canMoveLeft)

                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)

                Button(action: onMoveRight) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(canMoveRight ? 0.16 : 0.05)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(canMoveRight ? 0.95 : 0.32))
                .disabled(!canMoveRight)

                Button(action: onHide) {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.red.opacity(canHide ? 0.72 : 0.18)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(canHide ? 1.0 : 0.35))
                .disabled(!canHide)
                .help("隐藏此组件")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.84))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.9)
                    )
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }
}

struct HomeHiddenWidgetsRestoreCard: View {
    let hidden: [HomeDockWidgetKind]
    let onRestore: (HomeDockWidgetKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.cyan)
                Text("已隐藏组件")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(hidden) { kind in
                        Button {
                            onRestore(kind)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: kind.icon)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.cyan.opacity(0.9))
                                Text(kind.title)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.92))
                                Spacer(minLength: 0)
                                Image(systemName: "plus")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(Color.cyan)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.white.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                )
        )
    }
}

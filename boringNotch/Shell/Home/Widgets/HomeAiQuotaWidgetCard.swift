import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 3. Home AI Quota Quick Rings & Today Cost Card (LingYu Exclusive)

struct HomeAiQuotaWidgetCard: View {
    @ObservedObject private var manager = AiQuotaManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @Default(.notchExpandedSize) private var expandedSize

    var body: some View {
        let items = Array(manager.visibleSnapshots.prefix(3))
        let todayCost = manager.billingSummary?.today.costUSD ?? 0

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.13, blue: 0.19).opacity(0.95),
                    Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [Color.cyan.opacity(0.16), .clear],
                center: .topTrailing,
                startRadius: 4,
                endRadius: 130
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.cyan)
                    Text("AI 额度")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                    Text(String(format: "今日 $%.2f", todayCost))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.cyan.opacity(0.95))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.cyan.opacity(0.14)))

                    Button {
                        Task { await manager.refreshNow(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.70))
                            .rotationEffect(.degrees(manager.isRefreshing ? 360 : 0))
                            .animation(manager.isRefreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default, value: manager.isRefreshing)
                    }
                    .buttonStyle(.plain)
                    .help("立即刷新 AI 额度")
                }

                if items.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("点击配置 AI 账号")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("支持 Antigravity / Codex / Claude 等多账号同屏监控")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.50))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            miniRingCell(item)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .padding(11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.30, midOpacity: 0.05, bottomTrailingOpacity: 0.14),
                    lineWidth: 0.95
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .onTapGesture {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                manager.activeDeckSubMode = .aiQuota
                coordinator.currentView = .mediaDeck
            }
        }
        .onAppear {
            if manager.visibleSnapshots.isEmpty {
                Task { await manager.refreshNow(force: false) }
            }
        }
    }

    private func miniRingCell(_ item: AiQuotaSnapshotItem) -> some View {
        let primaryFrac = max(0, min(1, item.primaryRemainingPercent / 100.0))
        let secondaryFrac = item.secondary.map { max(0, min(1, $0.remainingPercent / 100.0)) }
        let ringColor: Color = {
            if item.primaryRemainingPercent <= 15 { return Color(red: 0.96, green: 0.30, blue: 0.30) }
            if item.primaryRemainingPercent <= 35 { return Color(red: 0.98, green: 0.65, blue: 0.14) }
            return item.provider?.brandColor ?? Color.cyan
        }()
        let ringSize: CGFloat = expandedSize == .standard ? 40 : (expandedSize == .large ? 50 : 60)
        let primaryStroke: CGFloat = expandedSize == .standard ? 3.4 : (expandedSize == .large ? 4.0 : 4.6)
        let secInset: CGFloat = expandedSize == .standard ? 4.8 : (expandedSize == .large ? 5.8 : 6.8)
        let iconSize: CGFloat = expandedSize == .standard ? 12 : (expandedSize == .large ? 14.5 : 17)
        let percentFont: CGFloat = expandedSize == .standard ? 10 : (expandedSize == .large ? 11.5 : 13)
        let titleFont: CGFloat = expandedSize == .standard ? 8.8 : (expandedSize == .large ? 9.8 : 10.8)

        return VStack(spacing: expandedSize == .standard ? 4 : 5) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.11), lineWidth: primaryStroke)
                Circle()
                    .trim(from: 0, to: primaryFrac)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: primaryStroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))

                if let sec = secondaryFrac {
                    Circle()
                        .inset(by: secInset)
                        .stroke(Color.white.opacity(0.08), lineWidth: 2.4)
                    Circle()
                        .inset(by: secInset)
                        .trim(from: 0, to: sec)
                        .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }

                if let p = item.provider {
                    AiProviderIconView(provider: p, size: iconSize)
                }
            }
            .frame(width: ringSize, height: ringSize)

            Text(item.formattedCenterText(showRemaining: showRemaining))
                .font(.system(size: percentFont, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)

            Text(item.cardTitle)
                .font(.system(size: titleFont, weight: .medium))
                .foregroundStyle(.white.opacity(0.54))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity)
    }
}

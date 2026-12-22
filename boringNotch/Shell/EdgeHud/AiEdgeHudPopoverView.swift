import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

// MARK: - Panel 2 SwiftUI Root: Crisp Aligned Popover (L1 / L2 / L3) with Spring Motion

struct AiEdgeHudPopoverRootView: View {
    @ObservedObject var state: AiEdgeHudState
    unowned let controller: AiEdgeHudController
    @ObservedObject var quota = AiQuotaManager.shared
    @ObservedObject var hub = LiveActivityHub.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @Default(.aiEdgeHudSide) private var sideRaw
    @Default(.aiEdgeHudSize) private var hudSize
    @Default(.enableShadow) private var enableShadow

    private var side: AiEdgeHudDockSide {
        AiEdgeHudDockSide(rawValue: sideRaw) ?? .left
    }

    private var contentAlignment: Alignment {
        switch side {
        case .left: return .leading
        case .right: return .trailing
        case .bottom: return .bottom
        }
    }

    private var popAnchor: UnitPoint {
        switch side {
        case .left: return .leading
        case .right: return .trailing
        case .bottom: return .bottom
        }
    }

    private var items: [AiQuotaSnapshotItem] {
        Array(quota.visibleSnapshots.prefix(12))
    }

    private func isMultiAccount(_ item: AiQuotaSnapshotItem) -> Bool {
        items.filter { $0.providerId == item.providerId }.count > 1
    }

    var body: some View {
        ZStack(alignment: contentAlignment) {
            switch state.popoverMode {
            case .none:
                EmptyView()
            case .hoverPill(let itemId, _):
                if let item = items.first(where: { $0.id == itemId }) {
                    EdgeHudHoverQuickPill(
                        item: item,
                        liveAgent: controller.matchingLiveAgent(for: item),
                        showAccountName: isMultiAccount(item),
                        showRemaining: showRemaining,
                        enableShadow: enableShadow,
                        side: side,
                        isPopoverVisible: state.isPopoverVisuallyActive,
                        scale: hudSize.scaleFactor
                    )
                    .id("hover-\(item.id)")
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: popAnchor)))
                }
            case .detailCard(let itemId, let anchorIdx):
                if let item = items.first(where: { $0.id == itemId }) {
                    let matchedAgents = controller.matchingLiveAgents(for: item)
                    EdgeHudDetailCardView(
                        item: item,
                        liveAgent: matchedAgents.first,
                        liveAgentCount: matchedAgents.count,
                        showRemaining: showRemaining,
                        showBurnRate: $state.showBurnRate,
                        hoveredBucketId: $state.hoveredChartBucketId,
                        enableShadow: enableShadow,
                        popAnchor: popAnchor,
                        isPopoverVisible: state.isPopoverVisuallyActive,
                        scale: hudSize.scaleFactor,
                        onAgentAction: { act, actId in
                            if act.type == .focusApp { controller.dismissPopover(collapseRail: true) }
                            hub.performAction(act, activityId: actId)
                        },
                        onOpenInbox: {
                            controller.openAgentInbox(anchorIndex: anchorIdx)
                        },
                        onOpenStatistics: {
                            controller.dismissPopover(collapseRail: true)
                            AiUsageStatisticsWindowController.shared.showWindow()
                        },
                        onOpenSettings: {
                            controller.dismissPopover(collapseRail: true)
                            SettingsWindowController.shared.showWindow(tab: "AiQuota")
                        }
                    )
                    .id("detail-\(item.id)")
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: popAnchor)))
                }
            case .agentReplyPill(let activityId, let anchorIndex):
                if let act = hub.externalActivities.first(where: { $0.id == activityId }) {
                    EdgeHudAgentReplyPill(
                        activity: act,
                        enableShadow: enableShadow,
                        scale: hudSize.scaleFactor,
                        onFocusApp: {
                            controller.openAgentReply(activityId: activityId, anchorIndex: anchorIndex)
                        },
                        onViewLater: {
                            controller.dismissPopover(collapseRail: !state.isRailHovered)
                        },
                        onOpenInbox: {
                            controller.openAgentInbox(anchorIndex: anchorIndex)
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.93, anchor: popAnchor)))
                }
            case .agentCard(let activityId, _):
                if let act = hub.externalActivities.first(where: { $0.id == activityId }) {
                    EdgeHudAgentActionCard(
                        activity: act,
                        enableShadow: enableShadow,
                        isPopoverVisible: state.isPopoverVisuallyActive,
                        scale: hudSize.scaleFactor,
                        onAction: { action in
                            // Validate approval action is still live before executing callback
                            if action.type == .callback {
                                let stillLive = hub.externalActivities.contains(where: { $0.id == act.id && $0.status == .waiting })
                                guard stillLive else {
                                    controller.dismissPopover(collapseRail: false)
                                    return
                                }
                            }
                            hub.performAction(action, activityId: act.id)
                            controller.dismissPopover(collapseRail: false)
                        },
                        onViewUsage: {
                            controller.dismissPopover(collapseRail: true)
                            AiUsageStatisticsWindowController.shared.showWindow()
                        },
                        onClose: {
                            controller.dismissPopover(collapseRail: false)
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: popAnchor)))
                }
            case .agentInbox:
                EdgeHudAgentInboxCard(
                    enableShadow: enableShadow,
                    scale: hudSize.scaleFactor,
                    onFocusRecord: { rec in
                        AgentCompletionInbox.shared.focusApp(for: rec)
                        controller.dismissPopover(collapseRail: true)
                    },
                    onClose: {
                        controller.dismissPopover(collapseRail: false)
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: popAnchor)))
            }
        }
        .padding(AiEdgeHudController.popoverMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: contentAlignment)
    }
}

// MARK: - L1 Minimal Hover Quick Pill (Exact 6pt Hug + Optional Live Agent Ticker)

struct EdgeHudHoverQuickPill: View {
    let item: AiQuotaSnapshotItem
    let liveAgent: LiveActivityItem?
    let showAccountName: Bool
    let showRemaining: Bool
    let enableShadow: Bool
    let side: AiEdgeHudDockSide
    let isPopoverVisible: Bool
    var scale: CGFloat = 1.0

    @State private var appeared = false

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let color = AiQuotaHealthHelper.percentTextColor(for: item, showRemaining: showRemaining)

        HStack(spacing: round(8 * scale)) {
            if showAccountName {
                HStack(spacing: round(4 * scale)) {
                    Text(item.cardTitle)
                        .font(.system(size: fs(11), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    if item.isActiveAccount == true {
                        Text("当前")
                            .font(.system(size: fs(8.5), weight: .bold))
                            .foregroundStyle(Color(red: 0.28, green: 0.90, blue: 0.56))
                            .padding(.horizontal, round(4.5 * scale))
                            .padding(.vertical, round(1 * scale))
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                    }
                }
            }

            if !item.available {
                Text(item.cardTitle)
                    .font(.system(size: fs(11), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                Text("未连接")
                    .font(.system(size: fs(10.5)))
                    .foregroundStyle(.white.opacity(0.48))
            } else if item.isBalanceBased {
                Text(item.cardTitle)
                    .font(.system(size: fs(10.5), weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Text(item.formattedCenterText(showRemaining: true))
                    .font(.system(size: fs(11.5), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                if let p = item.primary {
                    let pVal = Int(round(showRemaining ? p.remainingPercent : p.usedPercent))
                    HStack(spacing: round(3 * scale)) {
                        Text(shortWindowLabel(p.label))
                            .font(.system(size: fs(10.5), weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))
                        Text("\(pVal)%")
                            .font(.system(size: fs(11.5), weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(color)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                if let s = item.secondary {
                    let sVal = Int(round(showRemaining ? s.remainingPercent : s.usedPercent))
                    HStack(spacing: round(3 * scale)) {
                        Text(shortWindowLabel(s.label))
                            .font(.system(size: fs(10.5), weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))
                        Text("\(sVal)%")
                            .font(.system(size: fs(11.5), weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

            if let act = liveAgent, act.status == .running || act.status == .waiting {
                let tint: Color = act.status == .waiting ? .orange : .cyan
                HStack(spacing: round(4 * scale)) {
                    Circle().fill(tint).frame(width: round(5 * scale), height: round(5 * scale))
                    if act.status == .running, let started = act.startedAt {
                        if isPopoverVisible {
                            TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                                Text(formatLiveElapsed(since: started, at: tl.date))
                                    .font(.system(size: fs(10), weight: .bold, design: .monospaced))
                                    .foregroundStyle(tint)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        } else {
                            Text(formatLiveElapsed(since: started, at: Date()))
                                .font(.system(size: fs(10), weight: .bold, design: .monospaced))
                                .foregroundStyle(tint)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        Text("待确认")
                            .font(.system(size: fs(10), weight: .bold))
                            .foregroundStyle(tint)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, round(6 * scale))
                .padding(.vertical, round(2 * scale))
                .background(Capsule().fill(tint.opacity(0.16)))
            }
        }
        .padding(.horizontal, round(11 * scale))
        .frame(height: round(30 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.84))
            }
            .overlay(
                RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                    .strokeBorder(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16), lineWidth: 0.9)
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.22) : .clear,
            radius: enableShadow ? 4 : 0,
            y: enableShadow ? 1 : 0
        )
        .scaleEffect(appeared ? 1.0 : 0.94)
        .offset(x: appeared ? 0 : (side == .right ? 6 : (side == .left ? -6 : 0)), y: appeared ? 0 : (side == .bottom ? 6 : 0))
        .opacity(appeared ? 1.0 : 0.0)
        .onAppear {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                appeared = true
            }
        }
    }

    private func shortWindowLabel(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("5") { return "5h" }
        if lower.contains("7") || lower.contains("周") || lower.contains("week") { return "周" }
        if lower.contains("月") || lower.contains("month") { return "月" }
        return raw
    }
}

// MARK: - L2 Detail Card (1:1 agent-hud-open: Spring Pop + Live Agent Bar + Per-Provider Tokens & Hover Callout)

struct EdgeHudDetailCardView: View {
    let item: AiQuotaSnapshotItem
    let liveAgent: LiveActivityItem?
    var liveAgentCount: Int = 1
    let showRemaining: Bool
    @Binding var showBurnRate: Bool
    @Binding var hoveredBucketId: String?
    let enableShadow: Bool
    let popAnchor: UnitPoint
    let isPopoverVisible: Bool
    var scale: CGFloat = 1.0
    let onAgentAction: (LiveActivityAction, String) -> Void
    let onOpenInbox: () -> Void
    let onOpenStatistics: () -> Void
    let onOpenSettings: () -> Void

    @ObservedObject var manager = AiQuotaManager.shared
    @ObservedObject var inbox = AgentCompletionInbox.shared
    @Namespace private var modeToggleNS
    @State private var appeared = false

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let brand = item.provider?.brandColor ?? Color.cyan
        let health = AiQuotaHealthHelper.healthColor(for: item)
        let cardR = round(16 * scale)

        VStack(alignment: .leading, spacing: round(10 * scale)) {
            cardHeader
            if let act = liveAgent {
                liveAgentBar(act)
            }
            quotaSection(brand: brand, health: health)
            tokenChartSection(brand: brand)
            footerIconsBar
        }
        .padding(round(12 * scale))
        .frame(width: round(296 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.86))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .strokeBorder(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16), lineWidth: 0.95)
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4.5 : 0,
            y: enableShadow ? 1 : 0
        )
        .scaleEffect(appeared ? 1.0 : 0.93, anchor: popAnchor)
        .opacity(appeared ? 1.0 : 0.0)
        .onAppear {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                appeared = true
            }
        }
    }

    private var cardHeader: some View {
        HStack(spacing: round(8 * scale)) {
            if let p = item.provider {
                AiProviderIconView(provider: p, size: round(16 * scale))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.cardTitle)
                    .font(.system(size: fs(12.5), weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let sub = item.planLabel ?? item.accountLabel, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: fs(9.5)))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)

            if item.available && !item.isBalanceBased {
                // Top-right segmented toggle: `%` (Quota) | `flame` (Burn Rate) with sliding thumb
                HStack(spacing: 2) {
                    modeToggleButton(icon: "percent", active: !showBurnRate, help: "查看额度比例") {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) { showBurnRate = false }
                    }
                    modeToggleButton(icon: "flame.fill", active: showBurnRate, help: "查看消耗速率与预计耗尽时间") {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) { showBurnRate = true }
                    }
                }
                .padding(2)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }

            Button {
                Task {
                    await manager.refreshNow(force: true)
                    await manager.refreshBilling(forceRescan: false)
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: fs(10), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.58))
                    .frame(width: round(22 * scale), height: round(22 * scale))
                    .background(Circle().fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .help("刷新额度与账单")
        }
    }

    private func modeToggleButton(icon: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: fs(9.5), weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.45))
                .frame(width: round(22 * scale), height: round(18 * scale))
                .background {
                    if active {
                        Capsule()
                            .fill(Color.white.opacity(0.20))
                            .matchedGeometryEffect(id: "hudModeThumb", in: modeToggleNS)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// Compact inline live Agent activity bar shown inside L2 card when this provider has an active task.
    private func liveAgentBar(_ act: LiveActivityItem) -> some View {
        let tint: Color = {
            switch act.status {
            case .waiting: return .orange
            case .success: return .green
            case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
            case .quiet: return Color.white.opacity(0.65)
            case .unknown: return Color(red: 0.66, green: 0.55, blue: 0.98)
            case .running: return .cyan
            }
        }()
        return HStack(spacing: round(6 * scale)) {
            Circle().fill(tint).frame(width: round(6 * scale), height: round(6 * scale))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(act.title)
                        .font(.system(size: fs(10.5), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if liveAgentCount > 1 {
                        Text("\(liveAgentCount) 会话")
                            .font(.system(size: fs(8.5), weight: .bold))
                            .foregroundStyle(tint)
                            .padding(.horizontal, round(4 * scale))
                            .padding(.vertical, 1)
                            .background(Capsule().fill(tint.opacity(0.16)))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if (act.status == .quiet || act.status == .unknown), let lp = act.lastProgressAt {
                    let secs = max(1, Int(Date().timeIntervalSince(lp)))
                    Text(secs >= 60 ? "上次进展 \(secs / 60) 分钟前" : "上次进展 \(secs) 秒前")
                        .font(.system(size: fs(8.5)))
                        .foregroundStyle(.white.opacity(0.48))
                }
            }
            Spacer(minLength: 4)
            if (act.status == .running || act.status == .quiet), let started = act.startedAt {
                if isPopoverVisible && act.status == .running {
                    TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                        Text(formatLiveElapsed(since: started, at: tl.date))
                            .font(.system(size: fs(9.5), weight: .bold, design: .monospaced))
                            .foregroundStyle(tint)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    Text(formatLiveElapsed(since: started, at: Date()))
                        .font(.system(size: fs(9.5), weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if let primaryAct = act.actions.first {
                Button {
                    onAgentAction(primaryAct, act.id)
                } label: {
                    Text(primaryAct.label)
                        .font(.system(size: fs(9.5), weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, round(7 * scale))
                        .frame(height: round(19 * scale))
                        .background(Capsule().fill(tint))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, round(8 * scale))
        .padding(.vertical, round(6 * scale))
        .background(
            RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                .fill(tint.opacity(0.11))
                .overlay(
                    RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                        .strokeBorder(tint.opacity(0.28), lineWidth: 0.7)
                )
        )
    }

    @ViewBuilder
    private func quotaSection(brand: Color, health: Color) -> some View {
        VStack(alignment: .leading, spacing: round(7 * scale)) {
            if !item.available {
                Text(item.statusMessage ?? "暂未获取到该平台数据，请检查登录态或密钥")
                    .font(.system(size: fs(10.5)))
                    .foregroundStyle(.white.opacity(0.60))
                    .padding(.vertical, round(4 * scale))
            } else if item.isBalanceBased {
                HStack(spacing: round(8 * scale)) {
                    Circle().fill(health).frame(width: round(6 * scale), height: round(6 * scale))
                    Text("可用余额")
                        .font(.system(size: fs(11), weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                    Spacer()
                    Text(item.formattedCenterText(showRemaining: true))
                        .font(.system(size: fs(14), weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(health)
                }
            } else {
                if let p = item.primary {
                    singleLineQuotaRow(window: p, tint: health)
                }
                if let s = item.secondary {
                    let sUsed = s.usedPercent
                    let sColor = sUsed >= 90
                        ? Color(red: 0.94, green: 0.27, blue: 0.27)
                        : (sUsed >= 70 ? Color.orange : Color(red: 0.26, green: 0.84, blue: 0.52))
                    singleLineQuotaRow(window: s, tint: sColor)
                }
            }
        }
    }

    /// Clean compact reset string (`45m` / `4h 59m` / `5天 23h`) without trailing `后恢复` truncation.
    private func compactResetLabel(_ window: AiQuotaWindow) -> String {
        let raw = window.formattedResetCountdown()
        if raw.isEmpty { return "—" }
        return raw
            .replacingOccurrences(of: "后恢复", with: "")
            .replacingOccurrences(of: "后重置", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Single crisp horizontal row (`● 5小时  [━━──]  100%  4h 59m`) with numeric text transitions.
    private func singleLineQuotaRow(window: AiQuotaWindow, tint: Color) -> some View {
        let ratio = (showRemaining ? window.remainingPercent : window.usedPercent) / 100.0
        let pctInt = Int(round(showRemaining ? window.remainingPercent : window.usedPercent))
        let burn = AiQuotaHealthHelper.burnRateSummary(for: window)

        return HStack(spacing: round(7 * scale)) {
            Circle()
                .fill(tint)
                .frame(width: round(6 * scale), height: round(6 * scale))

            Text(window.label)
                .font(.system(size: fs(11), weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)
                .frame(width: round(54 * scale), alignment: .leading)

            GeometryReader { geo in
                let clamped = min(1.0, max(0.0, ratio))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.11))
                    if clamped > 0.005 {
                        Capsule()
                            .fill(tint)
                            .frame(width: max(4, geo.size.width * CGFloat(clamped)))
                            .animation(.spring(response: 0.35, dampingFraction: 0.82), value: clamped)
                    }
                }
            }
            .frame(width: round(58 * scale), height: max(4.5, 4.5 * scale))

            Spacer(minLength: 2)

            if showBurnRate {
                Text(burn.rateText)
                    .font(.system(size: fs(10.5), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(burn.isRisky ? Color.orange : Color(red: 0.26, green: 0.84, blue: 0.52))
                    .contentTransition(.numericText())
                    .fixedSize(horizontal: true, vertical: false)
                Text(burn.etaText)
                    .font(.system(size: fs(9.5), design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text("\(pctInt)%")
                    .font(.system(size: fs(11), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .contentTransition(.numericText())
                    .frame(width: round(36 * scale), alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                Text(compactResetLabel(window))
                    .font(.system(size: fs(9.5), design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .frame(minWidth: round(44 * scale), alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    /// Per-provider independent Tokens bar chart + floating hover callout card (1:1 agent-hud-open 00:09–00:10).
    @ViewBuilder
    private func tokenChartSection(brand: Color) -> some View {
        let providerSeries = manager.billingSummary?.daily30(forProvider: item.providerId)
        let prov30 = manager.billingSummary?.providerBreakdown(for: item.providerId, period: .last30Days)
        let provToday = manager.billingSummary?.providerBreakdown(for: item.providerId, period: .today)

        if let series = providerSeries {
            let slice = Array(series.suffix(30))
            let maxVal = max(1.0, slice.map { Double($0.tokens) > 0 ? Double($0.tokens) : $0.costUSD * 100_000 }.max() ?? 1.0)
            let hoveredBucket = slice.first(where: { $0.id == hoveredBucketId })
            let summaryTokens = prov30?.tokens ?? slice.reduce(0) { $0 + $1.tokens }
            let summaryCost = prov30?.costUSD ?? slice.reduce(0) { $0 + $1.costUSD }
            let chartH = round(46 * scale)

            VStack(alignment: .leading, spacing: round(6 * scale)) {
                HStack(spacing: round(6 * scale)) {
                    Text("Tokens")
                        .font(.system(size: fs(10.5), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    Text("30天 \(manager.formatTokenCount(summaryTokens)) · \(manager.formatBillingCost(summaryCost))")
                        .font(.system(size: fs(9.5), weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                GeometryReader { chartGeo in
                    HStack(alignment: .bottom, spacing: max(2, 2.5 * scale)) {
                        ForEach(Array(slice.enumerated()), id: \.element.id) { idx, bucket in
                            let metric = bucket.tokens > 0 ? Double(bucket.tokens) : bucket.costUSD * 100_000
                            let ratio = metric > 0 ? max(0.08, min(1.0, metric / maxVal)) : 0.04
                            let isHov = hoveredBucketId == bucket.id
                            let isLast = idx == slice.count - 1
                            let barColor: Color = isHov
                                ? .white
                                : (isLast
                                    ? Color(red: 0.45, green: 0.74, blue: 1.0)
                                    : (metric > 0 ? Color(red: 0.56, green: 0.44, blue: 0.94).opacity(0.78) : Color.white.opacity(0.09)))

                            RoundedRectangle(cornerRadius: round(2 * scale), style: .continuous)
                                .fill(barColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: max(3, (chartH - 4) * CGFloat(ratio)))
                                .scaleEffect(y: isHov ? 1.08 : 1.0, anchor: .bottom)
                                .animation(.spring(response: 0.20, dampingFraction: 0.76), value: isHov)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            guard chartGeo.size.width > 0, !slice.isEmpty else { return }
                            let rawIdx = Int(floor((loc.x / chartGeo.size.width) * CGFloat(slice.count)))
                            let clamped = max(0, min(slice.count - 1, rawIdx))
                            let targetId = slice[clamped].id
                            if hoveredBucketId != targetId {
                                hoveredBucketId = targetId
                            }
                        case .ended:
                            hoveredBucketId = nil
                        }
                    }
                }
                .frame(height: chartH)

                // A single permanent readout keeps the chart and pointer coordinates stable.
                let shortDate = hoveredBucket.map { String($0.date.suffix(5)) } ?? "今日"
                let tokens = hoveredBucket?.tokens ?? provToday?.tokens ?? 0
                let cost = hoveredBucket?.costUSD ?? provToday?.costUSD ?? 0
                HStack(spacing: round(8 * scale)) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(shortDate)
                            .font(.system(size: fs(8.5), weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.55))
                        HStack(spacing: round(4 * scale)) {
                            Circle().fill(brand).frame(width: round(5 * scale), height: round(5 * scale))
                            Text("\(manager.formatTokenCount(tokens)) tokens")
                                .font(.system(size: fs(10), weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(manager.formatBillingCost(cost))
                        .font(.system(size: fs(10.5), weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.cyan)
                }
                .padding(.horizontal, round(8 * scale))
                .lineLimit(1)
                .frame(height: round(34 * scale))
                .background(
                    RoundedRectangle(cornerRadius: round(7 * scale), style: .continuous)
                        .fill(Color(red: 0.10, green: 0.10, blue: 0.12).opacity(0.96))
                        .overlay(
                            RoundedRectangle(cornerRadius: round(7 * scale), style: .continuous)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
                        )
                )
                .allowsHitTesting(false)
            }
            .padding(.horizontal, round(9 * scale))
            .padding(.vertical, round(8 * scale))
            .background(
                RoundedRectangle(cornerRadius: round(10 * scale), style: .continuous)
                    .fill(Color.white.opacity(0.045))
            )
        } else {
            HStack(spacing: round(6 * scale)) {
                Text("Tokens")
                    .font(.system(size: fs(10), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                Text("该平台暂无本地 Token 日志")
                    .font(.system(size: fs(9.5)))
                    .foregroundStyle(.white.opacity(0.42))
            }
            .padding(.horizontal, round(9 * scale))
            .padding(.vertical, round(8 * scale))
            .background(
                RoundedRectangle(cornerRadius: round(10 * scale), style: .continuous)
                    .fill(Color.white.opacity(0.04))
            )
        }
    }

    private var footerIconsBar: some View {
        HStack {
            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: fs(11), weight: .medium))
                    .foregroundStyle(.white.opacity(0.50))
                    .frame(width: round(24 * scale), height: round(20 * scale))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("AI 额度与贴边 HUD 设置")

            Spacer()

            Button(action: onOpenInbox) {
                HStack(spacing: round(4 * scale)) {
                    Image(systemName: "tray.full")
                        .font(.system(size: fs(10), weight: .medium))
                    if inbox.unreadCount > 0 {
                        Text("\(inbox.unreadCount)")
                            .font(.system(size: fs(9), weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, round(4.5 * scale))
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.cyan))
                    }
                }
                .foregroundStyle(inbox.unreadCount > 0 ? .white.opacity(0.88) : .white.opacity(0.46))
                .frame(height: round(20 * scale))
                .padding(.horizontal, round(5 * scale))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看近期完成任务（\(inbox.records.count) 条）")

            Spacer()

            Button(action: onOpenStatistics) {
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: fs(11), weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: round(24 * scale), height: round(20 * scale))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开完整 AI 用量与账单统计大窗")
        }
    }
}

// MARK: - L3 Agent Completion Toast with "Focus App" & "View Later"

struct EdgeHudAgentReplyPill: View {
    let activity: LiveActivityItem
    let enableShadow: Bool
    var scale: CGFloat = 1.0
    let onFocusApp: () -> Void
    let onViewLater: () -> Void
    let onOpenInbox: () -> Void

    @ObservedObject private var inbox = AgentCompletionInbox.shared

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let isError = activity.status == .error
        let accent: Color = isError ? Color(red: 0.94, green: 0.27, blue: 0.27) : Color(red: 0.18, green: 0.80, blue: 0.44)

        VStack(alignment: .leading, spacing: round(7 * scale)) {
            HStack(spacing: round(6 * scale)) {
                Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: fs(11), weight: .semibold))
                    .foregroundStyle(accent)
                Text(activity.title)
                    .font(.system(size: fs(11), weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text("刚刚")
                    .font(.system(size: fs(9.5)))
                    .foregroundStyle(.white.opacity(0.45))
            }

            HStack(spacing: round(7 * scale)) {
                Button(action: onFocusApp) {
                    Text("切回应用")
                        .font(.system(size: fs(10), weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, round(9 * scale))
                        .frame(height: round(23 * scale))
                        .background(Capsule().fill(accent))
                }
                .buttonStyle(.plain)

                Button(action: onViewLater) {
                    Text("稍后查看")
                        .font(.system(size: fs(10), weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, round(9 * scale))
                        .frame(height: round(23 * scale))
                        .background(Capsule().fill(Color.white.opacity(0.11)))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                if inbox.unreadCount > 1 {
                    Button(action: onOpenInbox) {
                        Text("近期 \(inbox.unreadCount)")
                            .font(.system(size: fs(9.5), weight: .semibold))
                            .foregroundStyle(Color.cyan)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, round(11 * scale))
        .padding(.vertical, round(9 * scale))
        .frame(width: round(288 * scale))
        .background(
            RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                .fill(Color(red: 0.06, green: 0.06, blue: 0.07).opacity(0.97))
                .overlay(
                    RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                        .strokeBorder(accent.opacity(0.32), lineWidth: 0.85)
                )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4 : 0,
            y: enableShadow ? 1 : 0
        )
    }
}

// MARK: - L3 Recent Completed Agent Tasks Inbox Card

struct EdgeHudAgentInboxCard: View {
    let enableShadow: Bool
    var scale: CGFloat = 1.0
    let onFocusRecord: (AgentCompletionRecord) -> Void
    let onClose: () -> Void

    @ObservedObject private var inbox = AgentCompletionInbox.shared

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let cardR = round(16 * scale)
        VStack(alignment: .leading, spacing: round(8 * scale)) {
            HStack(spacing: round(6 * scale)) {
                Text("近期完成")
                    .font(.system(size: fs(12), weight: .bold))
                    .foregroundStyle(.white)
                if inbox.unreadCount > 0 {
                    Text("\(inbox.unreadCount)")
                        .font(.system(size: fs(9.5), weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, round(5.5 * scale))
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.cyan))
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: fs(9), weight: .bold))
                        .foregroundStyle(.white.opacity(0.52))
                        .frame(width: round(20 * scale), height: round(20 * scale))
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }

            if inbox.records.isEmpty {
                Text("近 24 小时暂无已完成的 Agent 任务")
                    .font(.system(size: fs(10.5)))
                    .foregroundStyle(.white.opacity(0.48))
                    .frame(maxWidth: .infinity, minHeight: round(44 * scale), alignment: .center)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: round(5 * scale)) {
                        ForEach(inbox.records) { rec in
                            HStack(spacing: round(7 * scale)) {
                                Circle()
                                    .fill(rec.isError ? Color.red : (rec.isUnread ? Color.cyan : Color.white.opacity(0.22)))
                                    .frame(width: round(5.5 * scale), height: round(5.5 * scale))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(rec.agentLabel)
                                            .font(.system(size: fs(10.5), weight: .semibold))
                                            .foregroundStyle(.white.opacity(rec.isUnread ? 0.96 : 0.72))
                                        Spacer(minLength: 4)
                                        Text(relativeTimeString(from: rec.completedAt))
                                            .font(.system(size: fs(9)))
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                    Text(rec.summary)
                                        .font(.system(size: fs(10)))
                                        .foregroundStyle(rec.isError ? Color(red: 0.98, green: 0.55, blue: 0.55) : .white.opacity(0.68))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                Button {
                                    inbox.remove(rec.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: fs(8), weight: .bold))
                                        .foregroundStyle(.white.opacity(0.38))
                                        .frame(width: round(16 * scale), height: round(16 * scale))
                                }
                                .buttonStyle(.plain)
                                .help("删除此条记录")
                            }
                            .padding(.horizontal, round(8 * scale))
                            .padding(.vertical, round(6 * scale))
                            .background(
                                RoundedRectangle(cornerRadius: round(8 * scale), style: .continuous)
                                    .fill(Color.white.opacity(rec.isUnread ? 0.08 : 0.04))
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onFocusRecord(rec)
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: round(230 * scale))
            }

            HStack {
                Button("全部已读") {
                    inbox.markAllRead()
                }
                .buttonStyle(.plain)
                .font(.system(size: fs(10), weight: .medium))
                .foregroundStyle(inbox.unreadCount > 0 ? Color.cyan : .white.opacity(0.35))
                .disabled(inbox.unreadCount == 0)

                Spacer()

                Button("清空") {
                    inbox.clearAll()
                }
                .buttonStyle(.plain)
                .font(.system(size: fs(10), weight: .medium))
                .foregroundStyle(inbox.records.isEmpty ? .white.opacity(0.35) : .white.opacity(0.68))
                .disabled(inbox.records.isEmpty)
            }
        }
        .padding(round(12 * scale))
        .frame(width: round(296 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.86))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .strokeBorder(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16), lineWidth: 0.95)
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4.5 : 0,
            y: enableShadow ? 1 : 0
        )
    }

    private func relativeTimeString(from date: Date) -> String {
        let secs = max(0, Int(Date().timeIntervalSince(date)))
        if secs < 45 { return "刚刚" }
        if secs < 3600 { return "\(secs / 60) 分钟前" }
        return "\(secs / 3600) 小时前"
    }
}

// MARK: - L3 Agent Approval / Reply Detail Card (1:1 agent-hud-open)

struct EdgeHudAgentActionCard: View {
    let activity: LiveActivityItem
    let enableShadow: Bool
    let isPopoverVisible: Bool
    var scale: CGFloat = 1.0
    let onAction: (LiveActivityAction) -> Void
    let onViewUsage: () -> Void
    let onClose: () -> Void

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let isWaiting = activity.status == .waiting
        let accent: Color = isWaiting
            ? Color(red: 0.96, green: 0.62, blue: 0.04)
            : (activity.status == .error ? Color(red: 0.94, green: 0.27, blue: 0.27) : Color(red: 0.18, green: 0.80, blue: 0.44))
        let cardR = round(16 * scale)

        VStack(alignment: .leading, spacing: round(9 * scale)) {
            HStack(spacing: round(6 * scale)) {
                Circle().fill(accent).frame(width: round(6.5 * scale), height: round(6.5 * scale))
                Text(isWaiting ? "等待审批" : (activity.status == .success ? "新回复" : "运行中"))
                    .font(.system(size: fs(11), weight: .bold))
                    .foregroundStyle(isWaiting ? accent : .white)
                Spacer()
                if activity.status == .running, let started = activity.startedAt {
                    if isPopoverVisible {
                        TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                            Text(formatLiveElapsed(since: started, at: tl.date))
                                .font(.system(size: fs(10), weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    } else {
                        Text(formatLiveElapsed(since: started, at: Date()))
                            .font(.system(size: fs(10), weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: fs(9), weight: .bold))
                        .foregroundStyle(.white.opacity(0.52))
                        .frame(width: round(20 * scale), height: round(20 * scale))
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }

            // Code/Summary box
            VStack(alignment: .leading, spacing: 4) {
                Text(activity.title)
                    .font(.system(size: fs(11.5), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(2)
                if !activity.compactText.isEmpty && !activity.title.contains(activity.compactText) {
                    Text(activity.compactText)
                        .font(.system(size: fs(10), design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(2)
                }
            }
            .padding(round(9 * scale))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                    .fill(Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                            .strokeBorder(isWaiting ? accent.opacity(0.35) : Color.white.opacity(0.08), lineWidth: 0.8)
                    )
            )

            // Bottom action row
            HStack(spacing: round(8 * scale)) {
                if !activity.actions.isEmpty {
                    ForEach(activity.actions.prefix(2)) { act in
                        let isDeny = act.label.contains("拒绝") || act.label.lowercased().contains("deny")
                        let isAllow = act.label.contains("允许") || act.label.lowercased().contains("allow")
                        Button {
                            onAction(act)
                        } label: {
                            Text(act.label)
                                .font(.system(size: fs(10.5), weight: .semibold))
                                .foregroundStyle(isDeny ? Color(red: 0.98, green: 0.45, blue: 0.45) : (isAllow ? .black : .white))
                                .padding(.horizontal, round(10 * scale))
                                .frame(height: round(26 * scale))
                                .background(
                                    RoundedRectangle(cornerRadius: round(7 * scale), style: .continuous)
                                        .fill(isAllow ? Color(red: 0.24, green: 0.84, blue: 0.46) : (isDeny ? Color.red.opacity(0.18) : Color.white.opacity(0.12)))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                } else {
                    Button(action: onViewUsage) {
                        HStack(spacing: 4) {
                            Image(systemName: "chart.bar")
                                .font(.system(size: fs(9.5)))
                            Text("查看用量")
                                .font(.system(size: fs(10), weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, round(8 * scale))
                        .frame(height: round(24 * scale))
                        .background(RoundedRectangle(cornerRadius: round(6 * scale)).fill(Color.white.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
        }
        .padding(round(12 * scale))
        .frame(width: round(292 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.86))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .strokeBorder(
                        isWaiting
                            ? AnyShapeStyle(accent.opacity(0.50))
                            : AnyShapeStyle(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16)),
                        lineWidth: 0.95
                    )
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.26) : .clear,
            radius: enableShadow ? 4.5 : 0,
            y: enableShadow ? 1 : 0
        )
    }
}

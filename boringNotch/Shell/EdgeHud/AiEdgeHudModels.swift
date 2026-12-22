import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

// MARK: - Enums & Burn-Rate Math

enum AiEdgeHudDisplayStyle: String, CaseIterable, Identifiable {
    case glowBar = "glowBar"
    case iconRail = "iconRail"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .glowBar: return "光晕细条（碰边滑出，推荐）"
        case .iconRail: return "常驻悬浮圆环胶囊"
        }
    }
}

enum AiEdgeHudDockSide: String, CaseIterable, Identifiable {
    case left = "left"
    case right = "right"
    case bottom = "bottom"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .left: return "屏幕左侧边缘"
        case .right: return "屏幕右侧边缘"
        case .bottom: return "屏幕底部边缘"
        }
    }
}

enum AiQuotaHealthHelper {
    static func healthColor(for item: AiQuotaSnapshotItem) -> Color {
        guard item.available else { return Color.white.opacity(0.28) }
        let worstRemaining: Double = {
            if let sec = item.secondary {
                return min(item.primaryRemainingPercent, sec.remainingPercent)
            }
            return item.primaryRemainingPercent
        }()
        let used = 100.0 - worstRemaining
        if used >= 90 {
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        } else if used >= 70 {
            return Color(red: 0.96, green: 0.65, blue: 0.14)
        } else {
            return item.provider?.brandColor ?? Color(red: 0.18, green: 0.80, blue: 0.44)
        }
    }

    static func percentTextColor(for item: AiQuotaSnapshotItem, showRemaining: Bool) -> Color {
        guard item.available else { return Color.white.opacity(0.42) }
        if item.isBalanceBased { return Color(red: 0.96, green: 0.78, blue: 0.26) }
        let remaining = item.primaryRemainingPercent
        if remaining <= 12 { return Color(red: 0.95, green: 0.34, blue: 0.34) }
        if remaining <= 30 { return Color(red: 0.96, green: 0.67, blue: 0.20) }
        return Color(red: 0.26, green: 0.84, blue: 0.52)
    }

    static func glowSegmentColor(for item: AiQuotaSnapshotItem) -> Color {
        guard item.available else { return Color.white.opacity(0.25) }
        let worstRemaining = item.secondary.map { min(item.primaryRemainingPercent, $0.remainingPercent) } ?? item.primaryRemainingPercent
        let used = 100.0 - worstRemaining
        if used >= 90 {
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        } else if used >= 70 {
            return Color(red: 0.96, green: 0.65, blue: 0.14)
        } else {
            return Color(red: 0.18, green: 0.80, blue: 0.44)
        }
    }

    static func burnRateSummary(for window: AiQuotaWindow, now: Date = Date()) -> (rateText: String, etaText: String, isRisky: Bool) {
        let used = window.usedPercent
        guard let epoch = window.resetEpoch, epoch > 0 else {
            return ("--/h", "无重置", false)
        }
        let remainingSec = max(0, epoch - now.timeIntervalSince1970)
        if remainingSec <= 30 {
            return ("重置中", "回满", false)
        }
        let lowerLabel = window.label.lowercased()
        let isWeekly = lowerLabel.contains("周") || lowerLabel.contains("7") || lowerLabel.contains("week") || remainingSec > 6 * 3600
        let totalWindowSec: Double = isWeekly ? (7 * 24 * 3600) : (5 * 3600)
        let elapsedSec = max(300, totalWindowSec - remainingSec)

        if used < 0.8 {
            return ("0.0%/\(isWeekly ? "天" : "h")", "安全", false)
        }

        let unitSec: Double = isWeekly ? 86400.0 : 3600.0
        let unitLabel = isWeekly ? "天" : "h"
        let ratePerUnit = used / (elapsedSec / unitSec)
        let rateText = String(format: "%.1f%%/%@", ratePerUnit, unitLabel)

        if window.remainingPercent <= 0.5 {
            return (rateText, "已耗尽", true)
        }

        let secPerPct = elapsedSec / used
        let etaSec = window.remainingPercent * secPerPct
        if etaSec < remainingSec {
            let mins = max(1, Int(etaSec / 60.0))
            let eta: String
            if mins < 60 {
                eta = "\(mins)m 耗尽"
            } else if mins < 48 * 60 {
                eta = "\(mins / 60)h \(mins % 60)m"
            } else {
                eta = "\(mins / (24 * 60))天"
            }
            return (rateText, eta, true)
        } else {
            let resetStr = window.formattedResetCountdown()
            return (rateText, resetStr.isEmpty ? "安全" : resetStr, false)
        }
    }

    /// Match a LiveActivityItem (Claude / Codex / Antigravity / Gemini / Copilot) to the right item in the rail.
    /// When a provider has multiple accounts (e.g. Antigravity), prefer:
    /// 1) Explicit account/email match in activity text
    /// 2) Currently logged-in local account (`isActiveAccount == true`)
    /// 3) Account showing active quota usage (`primaryRemainingPercent < 99.5`)
    /// 4) First matching account
    static func matchingItemIndex(for activity: LiveActivityItem, in items: [AiQuotaSnapshotItem]) -> Int? {
        let haystack = "\(activity.id) \(activity.icon) \(activity.title) \(activity.compactText ?? "")".lowercased()
        var candidates: [Int] = []
        for (idx, item) in items.enumerated() {
            let pid = item.providerId.lowercased()
            let title = item.cardTitle.lowercased()
            let acct = (item.accountLabel ?? "").lowercased()
            let matchesProvider = haystack.contains(pid)
                || (!title.isEmpty && haystack.contains(title))
                || (!acct.isEmpty && haystack.contains(acct))
                || (pid == "antigravity" && (haystack.contains("agy") || haystack.contains("反重力")))
                || (pid == "claude" && haystack.contains("anthropic"))
            if matchesProvider {
                candidates.append(idx)
            }
        }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }

        // 1. Explicit account/email match
        if let exact = candidates.first(where: { idx in
            let item = items[idx]
            let title = item.cardTitle.lowercased()
            let acct = (item.accountLabel ?? "").lowercased()
            return (!acct.isEmpty && haystack.contains(acct)) || (!title.isEmpty && title != item.providerId.lowercased() && haystack.contains(title))
        }) {
            return exact
        }

        // 2. Currently logged-in local account
        if let active = candidates.first(where: { items[$0].isActiveAccount == true }) {
            return active
        }

        // 3. Fallback: account actively consuming quota
        if let activeUsage = candidates.first(where: { items[$0].available && items[$0].primaryRemainingPercent < 99.5 }) {
            return activeUsage
        }

        return candidates[0]
    }
}

// MARK: - Popover Display Mode & Observable State

enum EdgeHudPopoverMode: Equatable {
    case none
    case hoverPill(itemId: String, anchorIndex: Int)
    case detailCard(itemId: String, anchorIndex: Int)
    case agentReplyPill(activityId: String, anchorIndex: Int)
    case agentCard(activityId: String, anchorIndex: Int)
    case agentInbox(anchorIndex: Int)

    var anchorIndex: Int {
        switch self {
        case .none: return 0
        case .hoverPill(_, let i), .detailCard(_, let i), .agentReplyPill(_, let i), .agentCard(_, let i), .agentInbox(let i):
            return i
        }
    }

    var isPinnedClickMode: Bool {
        switch self {
        case .detailCard, .agentCard, .agentReplyPill, .agentInbox: return true
        default: return false
        }
    }
}

@MainActor
final class AiEdgeHudState: ObservableObject {
    @Published var isRailHovered: Bool = false
    @Published var hoveredItemId: String? = nil
    @Published var selectedItemId: String? = nil
    @Published var popoverMode: EdgeHudPopoverMode = .none
    @Published var showBurnRate: Bool = false
    @Published var isDraggingEdge: Bool = false
    @Published var hoveredChartBucketId: String? = nil
    @Published var isRailVisuallyActive: Bool = true
    @Published var isPopoverVisuallyActive: Bool = false

    /// Development-time fallback toggle (must stay false in production so CA layers run exclusively).
    static let useLegacySwiftUIHudAnimations: Bool = false

    var isExpandedRail: Bool {
        let style = AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar
        return style == .iconRail
            || isRailHovered
            || selectedItemId != nil
            || popoverMode != .none
            || isDraggingEdge
    }

    func resetTransient() {
        hoveredItemId = nil
        selectedItemId = nil
        popoverMode = .none
        hoveredChartBucketId = nil
    }
}

// MARK: - Non-Activating Edge HUD Panel

final class AiEdgeHudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

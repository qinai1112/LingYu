//
//  LingYuAiWidget.swift
//  LingYuWidgetExtension
//
//  Native macOS Desktop WidgetKit Extension for LingYu (灵屿) AI Quota & Total Billing.
//  Supports all 4 official macOS desktop sizes:
//    - systemSmall (2x2), systemMedium (4x2), systemLarge (4x4), systemExtraLarge (8x4)
//  Reads shared App Group snapshots written by LingYu.app (zero network overhead in widget).
//

import Darwin
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Shared Snapshot Storage (Zero-TCC Application Support + App Group Fallback)

private enum LingYuWidgetShared {
    static let appGroupId = "group.theboringteam.boringnotch"
    static let fileName = "ai_widget_snapshot.json"
    static let defaultsKey = "ai_widget_snapshot_v1"

    static func loadSnapshot() -> LingYuWidgetPayload? {
        // 1. Primary: real-home Application Support/LingYuWidget (zero TCC gating under Ad-hoc signing)
        if let pw = getpwuid(getuid()), let homePtr = pw.pointee.pw_dir {
            let realHome = String(cString: homePtr)
            let fileURL = URL(fileURLWithPath: realHome, isDirectory: true)
                .appendingPathComponent("Library/Application Support/LingYuWidget", isDirectory: true)
                .appendingPathComponent(fileName)
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode(LingYuWidgetPayload.self, from: data) {
                return decoded
            }
        }
        // 2. Fallback: App Group container
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) {
            let fileURL = container.appendingPathComponent(fileName)
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode(LingYuWidgetPayload.self, from: data) {
                return decoded
            }
        }
        // 3. Fallback: App Group UserDefaults
        if let defaults = UserDefaults(suiteName: appGroupId),
           let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(LingYuWidgetPayload.self, from: data) {
            return decoded
        }
        return nil
    }
}

struct LingYuWidgetQuotaItem: Codable, Identifiable {
    let id: String
    let providerId: String
    let title: String
    let accountLabel: String?
    let iconAssetName: String
    let brandHex: String
    let available: Bool
    let isBalanceBased: Bool
    let primaryPercent: Double       // 0...100 (Always 5h / primary)
    let secondaryPercent: Double?    // 0...100 (Always 7d / weekly)
    let centerText: String
    let resetText: String
}

struct LingYuWidgetBillingProvider: Codable, Identifiable {
    let providerId: String
    let name: String
    let iconAssetName: String
    let brandHex: String
    let costUSD: Double
    let tokens: Int

    var id: String { providerId }
}

struct LingYuWidgetDailyPoint: Codable, Identifiable {
    let date: String
    let costUSD: Double
    let tokens: Int

    var id: String { date }
}

struct LingYuWidgetBillingPayload: Codable {
    let todayCostUSD: Double
    let todayTokens: Int
    let last30CostUSD: Double
    let last30Tokens: Int
    let allTimeCostUSD: Double
    let allTimeTokens: Int
    let currencyCNY: Bool
    let usdToCnyRate: Double
    let topProvidersAllTime: [LingYuWidgetBillingProvider]
    let daily30: [LingYuWidgetDailyPoint]
}

struct LingYuWidgetPayload: Codable {
    let generatedEpoch: Double
    let showRemaining: Bool
    let alertThreshold: Double
    let items: [LingYuWidgetQuotaItem]
    let billing: LingYuWidgetBillingPayload?

    static var placeholder: LingYuWidgetPayload {
        LingYuWidgetPayload(
            generatedEpoch: Date().timeIntervalSince1970,
            showRemaining: true,
            alertThreshold: 20,
            items: [
                LingYuWidgetQuotaItem(
                    id: "antigravity:1", providerId: "antigravity", title: "Antigravity",
                    accountLabel: "main", iconAssetName: "AiProviderAntigravity", brandHex: "#60BA7E",
                    available: true, isBalanceBased: false, primaryPercent: 78, secondaryPercent: 86,
                    centerText: "78%", resetText: "3h 24m"
                ),
                LingYuWidgetQuotaItem(
                    id: "codex", providerId: "codex", title: "Codex",
                    accountLabel: nil, iconAssetName: "AiProviderCodex", brandHex: "#38BDF8",
                    available: true, isBalanceBased: false, primaryPercent: 92, secondaryPercent: 74,
                    centerText: "92%", resetText: "4h 10m"
                ),
                LingYuWidgetQuotaItem(
                    id: "claude", providerId: "claude", title: "Claude",
                    accountLabel: nil, iconAssetName: "AiProviderClaude", brandHex: "#F97316",
                    available: true, isBalanceBased: false, primaryPercent: 64, secondaryPercent: 80,
                    centerText: "64%", resetText: "2h 15m"
                ),
                LingYuWidgetQuotaItem(
                    id: "gemini_web", providerId: "gemini_web", title: "Gemini",
                    accountLabel: nil, iconAssetName: "AiProviderGemini", brandHex: "#4285F4",
                    available: true, isBalanceBased: false, primaryPercent: 100, secondaryPercent: 95,
                    centerText: "100%", resetText: "Pro"
                )
            ],
            billing: LingYuWidgetBillingPayload(
                todayCostUSD: 12.40, todayTokens: 28_500_000,
                last30CostUSD: 342.80, last30Tokens: 780_000_000,
                allTimeCostUSD: 1280.50, allTimeTokens: 2_650_000_000,
                currencyCNY: false, usdToCnyRate: 7.25,
                topProvidersAllTime: [
                    LingYuWidgetBillingProvider(providerId: "claude", name: "Claude", iconAssetName: "AiProviderClaude", brandHex: "#F97316", costUSD: 620.0, tokens: 1_200_000_000),
                    LingYuWidgetBillingProvider(providerId: "codex", name: "Codex", iconAssetName: "AiProviderCodex", brandHex: "#38BDF8", costUSD: 410.0, tokens: 900_000_000),
                    LingYuWidgetBillingProvider(providerId: "antigravity", name: "Antigravity", iconAssetName: "AiProviderAntigravity", brandHex: "#60BA7E", costUSD: 250.5, tokens: 550_000_000)
                ],
                daily30: (0..<14).map { i in
                    LingYuWidgetDailyPoint(date: "day-\(i)", costUSD: Double((i * 7 + 5) % 24) + 3.0, tokens: 12_000_000)
                }
            )
        )
    }
}

// MARK: - Formatting & Color Helpers

private extension Color {
    static let lingYuCoral = Color(red: 0.94, green: 0.27, blue: 0.27)
    static let lingYuCyan = Color(red: 0.22, green: 0.74, blue: 0.97)

    init(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var val: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&val)
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

private func formatWidgetCost(_ usd: Double, billing: LingYuWidgetBillingPayload?, compact: Bool = false) -> String {
    let isCny = billing?.currencyCNY ?? false
    let rate = isCny ? (billing?.usdToCnyRate ?? 7.25) : 1.0
    let sym = isCny ? "¥" : "$"
    let val = usd * rate
    if compact && val >= 1000 {
        return String(format: "%@%.1fk", sym, val / 1000.0)
    }
    if val >= 100 {
        return String(format: "%@%.0f", sym, val)
    }
    return String(format: "%@%.1f", sym, val)
}

private func formatWidgetTokens(_ count: Int) -> String {
    let d = Double(count)
    if d >= 1_000_000_000 { return String(format: "%.2fB", d / 1_000_000_000.0) }
    if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000.0) }
    if d >= 1_000 { return String(format: "%.0fK", d / 1_000.0) }
    return "\(count)"
}

// MARK: - Timeline Provider

struct LingYuWidgetEntry: TimelineEntry {
    let date: Date
    let payload: LingYuWidgetPayload
    let isPlaceholder: Bool
}

struct LingYuAiTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> LingYuWidgetEntry {
        LingYuWidgetEntry(date: Date(), payload: .placeholder, isPlaceholder: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (LingYuWidgetEntry) -> Void) {
        if let live = LingYuWidgetShared.loadSnapshot(), !live.items.isEmpty {
            completion(LingYuWidgetEntry(date: Date(), payload: live, isPlaceholder: false))
        } else if context.isPreview {
            completion(LingYuWidgetEntry(date: Date(), payload: .placeholder, isPlaceholder: true))
        } else {
            let empty = LingYuWidgetPayload(generatedEpoch: 0, showRemaining: true, alertThreshold: 20, items: [], billing: nil)
            completion(LingYuWidgetEntry(date: Date(), payload: empty, isPlaceholder: false))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LingYuWidgetEntry>) -> Void) {
        let now = Date()
        let entry: LingYuWidgetEntry
        if let live = LingYuWidgetShared.loadSnapshot() {
            entry = LingYuWidgetEntry(date: now, payload: live, isPlaceholder: false)
        } else {
            // Never display fake sample providers (like Claude) on the live desktop!
            let empty = LingYuWidgetPayload(generatedEpoch: 0, showRemaining: true, alertThreshold: 20, items: [], billing: nil)
            entry = LingYuWidgetEntry(date: now, payload: empty, isPlaceholder: false)
        }
        // Main app triggers immediate WidgetCenter.shared.reloadAllTimelines() on every refresh;
        // 5-minute fallback keeps desktop widget synchronized even if reloaded externally.
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 5, to: now) ?? now.addingTimeInterval(300)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

// MARK: - Shared Dual Concentric Battery Ring View

private struct WidgetDualRingView: View {
    let item: LingYuWidgetQuotaItem
    let showRemaining: Bool
    let alertThreshold: Double
    let diameter: CGFloat
    let outerWidth: CGFloat
    let innerWidth: CGFloat

    var body: some View {
        let brand = Color(hexString: item.brandHex)
        let primaryLow = item.available && item.primaryPercent <= alertThreshold
        let secLow = item.available && ((item.secondaryPercent ?? 100) <= alertThreshold)

        let outerColor: Color = !item.available ? Color.white.opacity(0.24) : (primaryLow ? .lingYuCoral : brand)
        let innerColor: Color = !item.available ? Color.white.opacity(0.18) : (secLow ? .lingYuCoral : brand.opacity(0.78))

        let pRatio = item.available ? min(1.0, max(0.0, (showRemaining ? item.primaryPercent : (100.0 - item.primaryPercent)) / 100.0)) : 0.0
        let sRatio: Double? = {
            guard item.available, let s = item.secondaryPercent else { return nil }
            return min(1.0, max(0.0, (showRemaining ? s : (100.0 - s)) / 100.0))
        }()

        let innerDiameter = diameter - (outerWidth * 2.0 + 4.5)

        ZStack {
            // Outer Track (5-hour session window)
            Circle()
                .stroke(Color.white.opacity(0.12), lineWidth: outerWidth)

            if item.available && pRatio > 0.005 {
                Circle()
                    .trim(from: 0, to: CGFloat(pRatio))
                    .stroke(outerColor, style: StrokeStyle(lineWidth: outerWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()
            }

            // Inner Concentric Track & Arc (7-day weekly window)
            if let sr = sRatio {
                Circle()
                    .stroke(Color.white.opacity(0.09), lineWidth: innerWidth)
                    .frame(width: innerDiameter, height: innerDiameter)

                if sr > 0.005 {
                    Circle()
                        .trim(from: 0, to: CGFloat(sr))
                        .stroke(innerColor, style: StrokeStyle(lineWidth: innerWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: innerDiameter, height: innerDiameter)
                        .widgetAccentable()
                }
            }

            Text(item.centerText)
                .font(.system(size: diameter >= 52 ? (item.centerText.count >= 5 ? 10.5 : 12.5) : 9.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(item.available ? (primaryLow ? Color.lingYuCoral : Color.white) : Color.white.opacity(0.45))
                .lineLimit(1)
                .minimumScaleFactor(0.68)
                .padding(.horizontal, 4)
        }
        .frame(width: diameter, height: diameter)
    }
}

private struct WidgetBrandIcon: View {
    let assetName: String
    let brandHex: String
    let size: CGFloat

    var body: some View {
        Image(assetName)
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .foregroundStyle(Color(hexString: brandHex))
            .widgetAccentable()
    }
}

// MARK: - Widget 1: AI Quota Rings (Small / Medium / Large / ExtraLarge)

private struct LingYuAiQuotaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: LingYuWidgetEntry

    private var activeItems: [LingYuWidgetQuotaItem] {
        let avail = entry.payload.items.filter { $0.available }
        return avail.isEmpty ? entry.payload.items : avail
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallLayout
            case .systemMedium:
                mediumLayout
            case .systemLarge:
                largeLayout
            case .systemExtraLarge:
                extraLargeLayout
            default:
                mediumLayout
            }
        }
        .widgetURL(URL(string: "lingyu://ai-quota"))
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [
                    Color(red: 0.09, green: 0.10, blue: 0.13),
                    Color(red: 0.12, green: 0.13, blue: 0.17)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    // MARK: Small (2x2) — 2x2 Mini Dual Rings (matches Apple Battery widget)

    private var smallLayout: some View {
        let list = Array(activeItems.prefix(4))
        return VStack(spacing: 6) {
            if list.isEmpty {
                emptyPlaceholder(compact: true)
            } else if list.count == 1, let single = list.first {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        WidgetBrandIcon(assetName: single.iconAssetName, brandHex: single.brandHex, size: 12)
                        Text(single.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    WidgetDualRingView(
                        item: single,
                        showRemaining: entry.payload.showRemaining,
                        alertThreshold: entry.payload.alertThreshold,
                        diameter: 74,
                        outerWidth: 6.2,
                        innerWidth: 3.4
                    )
                    Text(single.resetText.isEmpty ? "实时监测中" : single.resetText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.60))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 8) {
                    ForEach(list) { item in
                        VStack(spacing: 3) {
                            WidgetDualRingView(
                                item: item,
                                showRemaining: entry.payload.showRemaining,
                                alertThreshold: entry.payload.alertThreshold,
                                diameter: 44,
                                outerWidth: 4.0,
                                innerWidth: 2.3
                            )
                            HStack(spacing: 2.5) {
                                WidgetBrandIcon(assetName: item.iconAssetName, brandHex: item.brandHex, size: 9.5)
                                Text(item.title)
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.88))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(2)
    }

    // MARK: Medium (4x2 — Star Layout for Left-2nd Desktop Slot!)

    private var mediumLayout: some View {
        let list = Array(activeItems.prefix(4))
        return VStack(spacing: 8) {
            headerBar(showBillingPill: true)

            if list.isEmpty {
                emptyPlaceholder(compact: false)
            } else {
                HStack(spacing: list.count <= 3 ? 14 : 8) {
                    ForEach(list) { item in
                        ringColumnCell(item: item, diameter: list.count <= 3 ? 60 : 54)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(2)
    }

    // MARK: Large (4x4) — Top 4 Dual Rings + Bottom Billing & 14-Day Trend

    private var largeLayout: some View {
        let list = Array(activeItems.prefix(4))
        return VStack(spacing: 10) {
            headerBar(showBillingPill: false)

            if list.isEmpty {
                emptyPlaceholder(compact: false)
                    .frame(height: 112)
            } else {
                HStack(spacing: list.count <= 3 ? 14 : 8) {
                    ForEach(list) { item in
                        ringColumnCell(item: item, diameter: 56)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            if let b = entry.payload.billing {
                billingBottomSection(b, barCount: 14)
            } else {
                Text("打开灵屿「AI 额度」即可自动统计今日 / 近 30 天 / 历史全部账单")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(2)
    }

    // MARK: ExtraLarge (8x4) — Left up to 8 Dual Rings + Right Full Billing

    private var extraLargeLayout: some View {
        let list = Array(activeItems.prefix(8))
        return HStack(spacing: 14) {
            VStack(spacing: 10) {
                headerBar(showBillingPill: false)
                if list.isEmpty {
                    emptyPlaceholder(compact: false)
                } else {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
                        spacing: 12
                    ) {
                        ForEach(list) { item in
                            ringColumnCell(item: item, diameter: 54)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(width: 1)
                .padding(.vertical, 4)

            if let b = entry.payload.billing {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("全周期总账单")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Text(b.currencyCNY ? "CNY ¥" : "USD $")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.lingYuCyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.lingYuCyan.opacity(0.16)))
                    }
                    billingBottomSection(b, barCount: 24)
                }
                .frame(width: 280)
            }
        }
        .padding(4)
    }

    // MARK: Reusable Subviews

    private func headerBar(showBillingPill: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "sparkle")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.lingYuCyan)
                    .widgetAccentable()
                Text("AI 额度")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
            }

            Spacer(minLength: 4)

            if showBillingPill, let b = entry.payload.billing {
                let todayStr = formatWidgetCost(b.todayCostUSD, billing: b, compact: true)
                let allStr = formatWidgetCost(b.allTimeCostUSD, billing: b, compact: true)
                Text("今日 \(todayStr) · 全部 \(allStr)")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.lingYuCyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.lingYuCyan.opacity(0.14)))
                    .lineLimit(1)
            }

            if entry.payload.generatedEpoch > 0 {
                let dt = Date(timeIntervalSince1970: entry.payload.generatedEpoch)
                Text(dt.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.45))
            }
        }
    }

    private func ringColumnCell(item: LingYuWidgetQuotaItem, diameter: CGFloat) -> some View {
        let secLow = item.available && ((item.secondaryPercent ?? 100) <= entry.payload.alertThreshold)
        let secondLine: String = {
            if let sec = item.secondaryPercent {
                let val = Int(round(entry.payload.showRemaining ? sec : (100.0 - sec)))
                return "周 \(val)%"
            }
            return item.resetText.isEmpty ? "实时" : item.resetText
        }()

        return VStack(spacing: 5) {
            WidgetDualRingView(
                item: item,
                showRemaining: entry.payload.showRemaining,
                alertThreshold: entry.payload.alertThreshold,
                diameter: diameter,
                outerWidth: 4.8,
                innerWidth: 2.7
            )

            VStack(spacing: 1.5) {
                HStack(spacing: 3) {
                    WidgetBrandIcon(assetName: item.iconAssetName, brandHex: item.brandHex, size: 10.5)
                    Text(item.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Text(secondLine)
                    .font(.system(size: 9, weight: secLow ? .semibold : .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(secLow ? Color.lingYuCoral : Color.white.opacity(0.55))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func billingBottomSection(_ b: LingYuWidgetBillingPayload, barCount: Int) -> some View {
        let recent = Array(b.daily30.suffix(barCount))
        let maxDay = max(0.01, recent.map(\.costUSD).max() ?? 0.01)

        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                billingStatTile(title: "今日", cost: formatWidgetCost(b.todayCostUSD, billing: b), tokens: formatWidgetTokens(b.todayTokens), highlight: true)
                billingStatTile(title: "近 30 天", cost: formatWidgetCost(b.last30CostUSD, billing: b, compact: true), tokens: formatWidgetTokens(b.last30Tokens), highlight: false)
                billingStatTile(title: "历史全部", cost: formatWidgetCost(b.allTimeCostUSD, billing: b, compact: true), tokens: formatWidgetTokens(b.allTimeTokens), highlight: false)
            }

            if !recent.isEmpty {
                GeometryReader { geo in
                    let h = max(14, geo.size.height)
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(Array(recent.enumerated()), id: \.element.id) { idx, pt in
                            let ratio = pt.costUSD > 0 ? max(0.08, min(1.0, pt.costUSD / maxDay)) : 0.04
                            let isToday = idx == recent.count - 1
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(isToday ? Color.lingYuCyan : (pt.costUSD > 0 ? Color.lingYuCyan.opacity(0.48) : Color.white.opacity(0.10)))
                                .frame(maxWidth: .infinity)
                                .frame(height: max(3, h * ratio))
                                .widgetAccentable()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                .frame(height: 36)
            }

            if !b.topProvidersAllTime.isEmpty {
                HStack(spacing: 8) {
                    ForEach(b.topProvidersAllTime.prefix(3)) { p in
                        HStack(spacing: 3.5) {
                            WidgetBrandIcon(assetName: p.iconAssetName, brandHex: p.brandHex, size: 10)
                            Text(p.name)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.75))
                                .lineLimit(1)
                            Text(formatWidgetCost(p.costUSD, billing: b, compact: true))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func billingStatTile(title: String, cost: String, tokens: String, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.55))
            Text(cost)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(highlight ? Color.lingYuCyan : Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .widgetAccentable()
            Text(tokens)
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.45))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
    }

    private func emptyPlaceholder(compact: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: compact ? 20 : 24, weight: .light))
                .foregroundStyle(Color.lingYuCyan)
            Text(compact ? "请先打开灵屿" : "打开灵屿并刷新 AI 额度即可自动同步")
                .font(.system(size: compact ? 10 : 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.72))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Widget 2: Dedicated AI Total Billing Widget (Small / Medium / Large)

private struct LingYuAiBillingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: LingYuWidgetEntry

    var body: some View {
        Group {
            if let b = entry.payload.billing {
                switch family {
                case .systemSmall:
                    smallBilling(b)
                case .systemMedium:
                    mediumBilling(b)
                default:
                    largeBilling(b)
                }
            } else {
                VStack(spacing: 5) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(Color.lingYuCyan)
                    Text("打开灵屿同步 AI 账单")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.72))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .widgetURL(URL(string: "lingyu://ai-billing"))
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [
                    Color(red: 0.09, green: 0.10, blue: 0.13),
                    Color(red: 0.12, green: 0.13, blue: 0.17)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private func smallBilling(_ b: LingYuWidgetBillingPayload) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.lingYuCyan)
                Text("AI 账单")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
            }

            Spacer(minLength: 0)

            Text("今日")
                .font(.system(size: 9.5))
                .foregroundStyle(Color.white.opacity(0.55))
            Text(formatWidgetCost(b.todayCostUSD, billing: b))
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.lingYuCyan)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .widgetAccentable()

            Divider().overlay(Color.white.opacity(0.10))

            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("近30天")
                        .font(.system(size: 8.5))
                        .foregroundStyle(Color.white.opacity(0.50))
                    Text(formatWidgetCost(b.last30CostUSD, billing: b, compact: true))
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text("全部")
                        .font(.system(size: 8.5))
                        .foregroundStyle(Color.white.opacity(0.50))
                    Text(formatWidgetCost(b.allTimeCostUSD, billing: b, compact: true))
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(2)
    }

    private func mediumBilling(_ b: LingYuWidgetBillingPayload) -> some View {
        let recent = Array(b.daily30.suffix(16))
        let maxDay = max(0.01, recent.map(\.costUSD).max() ?? 0.01)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.lingYuCyan)
                    Text("AI 总账单")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Spacer(minLength: 0)
                Text("今日 \(formatWidgetCost(b.todayCostUSD, billing: b))")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.lingYuCyan)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .widgetAccentable()
                Text("近30天 \(formatWidgetCost(b.last30CostUSD, billing: b, compact: true)) · 全部 \(formatWidgetCost(b.allTimeCostUSD, billing: b, compact: true))")
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                Text("\(formatWidgetTokens(b.allTimeTokens)) total tokens")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { geo in
                    let h = max(16, geo.size.height)
                    HStack(alignment: .bottom, spacing: 2.5) {
                        ForEach(Array(recent.enumerated()), id: \.element.id) { idx, pt in
                            let ratio = pt.costUSD > 0 ? max(0.08, min(1.0, pt.costUSD / maxDay)) : 0.04
                            let isToday = idx == recent.count - 1
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(isToday ? Color.lingYuCyan : (pt.costUSD > 0 ? Color.lingYuCyan.opacity(0.5) : Color.white.opacity(0.10)))
                                .frame(maxWidth: .infinity)
                                .frame(height: max(3, h * ratio))
                                .widgetAccentable()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                .frame(height: 52)

                ForEach(b.topProvidersAllTime.prefix(2)) { p in
                    HStack(spacing: 4) {
                        WidgetBrandIcon(assetName: p.iconAssetName, brandHex: p.brandHex, size: 10)
                        Text(p.name)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.80))
                            .lineLimit(1)
                        Spacer()
                        Text(formatWidgetCost(p.costUSD, billing: b, compact: true))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(width: 146)
        }
        .padding(2)
    }

    private func largeBilling(_ b: LingYuWidgetBillingPayload) -> some View {
        let recent = Array(b.daily30.suffix(24))
        let maxDay = max(0.01, recent.map(\.costUSD).max() ?? 0.01)
        let maxProv = max(0.01, b.topProvidersAllTime.first?.costUSD ?? 1.0)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 4) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.lingYuCyan)
                    Text("灵屿 · AI 总账单")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Spacer()
                Text(b.currencyCNY ? "CNY ¥" : "USD $")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.lingYuCyan)
            }

            HStack(spacing: 8) {
                statBox("今日", formatWidgetCost(b.todayCostUSD, billing: b), formatWidgetTokens(b.todayTokens), true)
                statBox("近 30 天", formatWidgetCost(b.last30CostUSD, billing: b, compact: true), formatWidgetTokens(b.last30Tokens), false)
                statBox("历史全部", formatWidgetCost(b.allTimeCostUSD, billing: b, compact: true), formatWidgetTokens(b.allTimeTokens), false)
            }

            GeometryReader { geo in
                let h = max(24, geo.size.height)
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(recent.enumerated()), id: \.element.id) { idx, pt in
                        let ratio = pt.costUSD > 0 ? max(0.08, min(1.0, pt.costUSD / maxDay)) : 0.04
                        let isToday = idx == recent.count - 1
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(isToday ? Color.lingYuCyan : (pt.costUSD > 0 ? Color.lingYuCyan.opacity(0.5) : Color.white.opacity(0.10)))
                            .frame(maxWidth: .infinity)
                            .frame(height: max(3, h * ratio))
                            .widgetAccentable()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .frame(height: 66)

            VStack(spacing: 7) {
                ForEach(b.topProvidersAllTime.prefix(3)) { p in
                    let ratio = min(1.0, max(0.06, p.costUSD / maxProv))
                    VStack(spacing: 3) {
                        HStack(spacing: 5) {
                            WidgetBrandIcon(assetName: p.iconAssetName, brandHex: p.brandHex, size: 11)
                            Text(p.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                            Spacer()
                            Text("\(formatWidgetCost(p.costUSD, billing: b)) · \(formatWidgetTokens(p.tokens))")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.78))
                        }
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.09))
                                Capsule().fill(Color(hexString: p.brandHex))
                                    .frame(width: max(6, g.size.width * ratio))
                                    .widgetAccentable()
                            }
                        }
                        .frame(height: 4)
                    }
                }
            }
        }
        .padding(4)
    }

    private func statBox(_ title: String, _ cost: String, _ tokens: String, _ accent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 9.5)).foregroundStyle(Color.white.opacity(0.55))
            Text(cost)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(accent ? Color.lingYuCyan : .white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .widgetAccentable()
            Text(tokens).font(.system(size: 8.5, design: .monospaced)).foregroundStyle(Color.white.opacity(0.45))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

// MARK: - Widget Definitions & Bundle

struct LingYuAiQuotaWidget: Widget {
    let kind: String = "LingYuAiQuotaWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: LingYuAiTimelineProvider()) { entry in
            LingYuAiQuotaWidgetView(entry: entry)
        }
        .configurationDisplayName("AI 额度")
        .description("以苹果电量双圆环实时展示各平台 5 小时（外环）与 7 天（内环）AI 剩余配额及总账单。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
    }
}

struct LingYuAiBillingWidget: Widget {
    let kind: String = "LingYuAiBillingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: LingYuAiTimelineProvider()) { entry in
            LingYuAiBillingWidgetView(entry: entry)
        }
        .configurationDisplayName("AI 总账单")
        .description("汇总展示今日、近 30 天与历史全部 AI Token 消耗与 API 估算费用趋势。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct LingYuWidgetBundle: WidgetBundle {
    var body: some Widget {
        LingYuAiQuotaWidget()
        LingYuAiBillingWidget()
    }
}

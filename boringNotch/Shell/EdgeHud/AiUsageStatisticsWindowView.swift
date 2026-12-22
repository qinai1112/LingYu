import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI


@MainActor
final class AiUsageStatisticsWindowController: NSObject, NSWindowDelegate {
    static let shared = AiUsageStatisticsWindowController()
    private var window: NSWindow?

    func showWindow() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await AiQuotaManager.shared.refreshBilling(forceRescan: false) }
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 690, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "灵屿 · AI 用量与账单统计"
        win.titlebarAppearsTransparent = true
        win.backgroundColor = NSColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.center()
        win.delegate = self

        let host = NSHostingView(rootView: AiUsageStatisticsWindowView().preferredColorScheme(.dark))
        win.contentView = host
        window = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        Task {
            await AiQuotaManager.shared.refreshBilling(forceRescan: false)
            await AiQuotaManager.shared.refreshNow(force: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

struct AiUsageStatisticsWindowView: View {
    @ObservedObject var manager = AiQuotaManager.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @State private var hoveredBucket: AiBillingDailyBucket? = nil
    @State private var scrolledQuotaId: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            topControlsBar

            if let summary = manager.billingSummary {
                summaryContent(summary)
            } else {
                loadingState
            }
        }
        .padding(18)
        .frame(width: 690, height: 500)
        .background(Color(red: 0.04, green: 0.04, blue: 0.05))
    }

    private var loadingState: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.regular)
            Text("正在扫描本机历史用量与账单…")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var topControlsBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(AiBillingPeriod.allCases) { period in
                    let sel = manager.billingPeriod == period
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            manager.billingPeriod = period
                        }
                    } label: {
                        Text(period.title)
                            .font(.system(size: 11.5, weight: sel ? .semibold : .medium))
                            .foregroundStyle(sel ? Color.black : Color.white.opacity(0.75))
                            .padding(.horizontal, 11)
                            .frame(height: 24)
                            .background(Capsule().fill(sel ? Color.cyan : Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Capsule().fill(Color.white.opacity(0.06)))

            Spacer()

            Button {
                manager.billingCurrencyCNY.toggle()
            } label: {
                Text(manager.billingCurrencyCNY ? "人民币 (¥)" : "美元 ($)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
            }
            .buttonStyle(.plain)

            Button {
                Task {
                    await manager.refreshBilling(forceRescan: true)
                    await manager.refreshNow(force: true)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(manager.isRefreshingBilling ? "扫描中…" : "重新扫描")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Color.black)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(Color.cyan))
            }
            .buttonStyle(.plain)
            .disabled(manager.isRefreshingBilling)
        }
        .padding(.top, 10)
    }

    private func summaryContent(_ summary: AiBillingSummary) -> some View {
        let totals = summary.totals(for: manager.billingPeriod)
        let activeDays = summary.daily30.filter { $0.tokens > 0 || $0.costUSD > 0 }.count
        let avgDaily = activeDays > 0 ? (summary.last30Days.costUSD / Double(activeDays)) : 0
        let maxDaily = max(0.01, summary.daily30.map(\.costUSD).max() ?? 0.01)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                kpiCard(title: "\(manager.billingPeriod.title)估算花费", value: manager.formatBillingCost(totals.costUSD), tint: .white)
                kpiCard(title: "\(manager.billingPeriod.title) Token 总量", value: manager.formatTokenCount(totals.tokens), tint: .cyan)
                kpiCard(title: "近 30 日活跃天数", value: "\(activeDays) 天", tint: Color(red: 0.18, green: 0.80, blue: 0.44))
                kpiCard(title: "活跃日均估算", value: manager.formatBillingCost(avgDaily), tint: .orange)
            }

            heatmapAndBarsCard(daily: summary.daily30, maxDaily: maxDaily)

            HStack(alignment: .top, spacing: 10) {
                providerBreakdownCard(totals: totals)
                liveQuotasCard
            }
        }
    }

    private func heatmapAndBarsCard(daily: [AiBillingDailyBucket], maxDaily: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("近 30 日用量热力图与每日趋势")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                Spacer()
                if let hb = hoveredBucket {
                    Text("\(hb.date) · \(manager.formatBillingCost(hb.costUSD)) · \(manager.formatTokenCount(hb.tokens)) tokens")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.cyan)
                } else {
                    Text("悬停任意方块或柱条查看单日明细")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
            }

            heatmapStrip(daily: daily, maxDaily: maxDaily)
            dailyBarsStrip(daily: daily, maxDaily: maxDaily)
        }
        .padding(12)
        .background(cardSurface)
    }

    private func heatmapStrip(daily: [AiBillingDailyBucket], maxDaily: Double) -> some View {
        HStack(spacing: 4) {
            ForEach(daily) { bucket in
                let intensity = bucket.costUSD > 0 ? max(0.18, min(1.0, bucket.costUSD / maxDaily)) : 0.0
                let isHov = hoveredBucket?.id == bucket.id
                let fillCol: Color = intensity > 0 ? Color.cyan.opacity(intensity) : Color.white.opacity(0.07)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(fillCol)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(isHov ? Color.white : Color.clear, lineWidth: 1.2)
                    )
                    .frame(height: 18)
                    .preciseHover { over in
                        hoveredBucket = over ? bucket : (hoveredBucket?.id == bucket.id ? nil : hoveredBucket)
                    }
            }
        }
    }

    private func dailyBarsStrip(daily: [AiBillingDailyBucket], maxDaily: Double) -> some View {
        let lastIndex = daily.count - 1
        return HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(daily.enumerated()), id: \.element.id) { idx, bucket in
                let ratio = bucket.costUSD > 0 ? max(0.06, min(1.0, bucket.costUSD / maxDaily)) : 0.03
                let isHov = hoveredBucket?.id == bucket.id
                let barColor: Color = isHov
                    ? Color.white
                    : (idx == lastIndex ? Color.cyan : (bucket.costUSD > 0 ? Color.cyan.opacity(0.58) : Color.white.opacity(0.08)))
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(barColor)
                    .frame(maxWidth: .infinity)
                    .frame(height: max(4, 92.0 * CGFloat(ratio)))
                    .preciseHover { over in
                        hoveredBucket = over ? bucket : (hoveredBucket?.id == bucket.id ? nil : hoveredBucket)
                    }
            }
        }
        .frame(height: 96, alignment: .bottom)
    }

    private func providerBreakdownCard(totals: AiBillingPeriodTotals) -> some View {
        let maxProv = max(0.001, totals.byProvider.first?.costUSD ?? 1.0)
        return VStack(alignment: .leading, spacing: 8) {
            Text("按厂商消费分布（\(manager.billingPeriod.title)）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))

            if totals.byProvider.isEmpty {
                Text("该周期暂无本地扫描记录")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ForEach(totals.byProvider.prefix(5)) { item in
                    providerBreakdownRow(item: item, totalCost: totals.costUSD, maxProv: maxProv)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardSurface)
    }

    private func providerBreakdownRow(item: AiBillingProviderItem, totalCost: Double, maxProv: Double) -> some View {
        let p = item.provider
        let color = p?.brandColor ?? Color.cyan
        let share = totalCost > 0 ? Int(round(item.costUSD / totalCost * 100)) : 0
        let frac = CGFloat(min(1.0, max(0.0, item.costUSD / maxProv)))

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let p { AiProviderIconView(provider: p, size: 12) }
                Text(p?.displayName ?? item.providerId)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                Spacer()
                Text("\(share)% · \(manager.formatTokenCount(item.tokens)) · \(manager.formatBillingCost(item.costUSD))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.75))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule().fill(color).frame(width: max(4, g.size.width * frac))
                }
            }
            .frame(height: 5)
        }
    }

    private var liveQuotasCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前实时额度总览")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))

            ScrollView(.vertical) {
                VStack(spacing: 6) {
                    ForEach(manager.visibleSnapshots) { item in
                        liveQuotaRow(item)
                            .id(item.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.never)
            .scrollPosition(id: $scrolledQuotaId)
            .onChange(of: scrolledQuotaId) { _, newId in
                if let newId {
                    NotchInteractionCoordinator.shared.rememberScrollItem(newId, forPage: "aiUsageQuotas")
                }
            }
            .onAppear {
                if scrolledQuotaId == nil,
                   let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "aiUsageQuotas"),
                   manager.visibleSnapshots.contains(where: { $0.id == saved }) {
                    scrolledQuotaId = saved
                }
            }
        }
        .padding(12)
        .frame(width: 245, alignment: .topLeading)
        .frame(maxHeight: .infinity)
        .background(cardSurface)
    }

    private func liveQuotaRow(_ item: AiQuotaSnapshotItem) -> some View {
        let c = AiQuotaHealthHelper.healthColor(for: item)
        return HStack(spacing: 6) {
            if let p = item.provider { AiProviderIconView(provider: p, size: 12) }
            Text(item.cardTitle)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.9))
                .lineLimit(1)
            Spacer()
            Text(item.formattedCenterText(showRemaining: showRemaining))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(c)
            if let sec = item.secondary {
                let secVal = Int(round(showRemaining ? sec.remainingPercent : sec.usedPercent))
                Text("周 \(secVal)%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
            )
    }

    private func kpiCard(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.55))
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
    }
}

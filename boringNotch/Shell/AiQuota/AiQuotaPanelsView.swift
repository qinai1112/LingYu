import AppKit
import Defaults
import SwiftUI
import WebKit

// MARK: - MediaDeck Embedded AI Quota Panel

struct AiQuotaPanelView: View {
    @ObservedObject var manager = AiQuotaManager.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @Default(.aiQuotaAlertThreshold) private var alertThreshold

    var body: some View {
        let items = manager.visibleSnapshots

        Group {
            if manager.deckViewMode == .billing {
                AiBillingPanelView()
                    .transition(.opacity)
            } else if manager.deckViewMode == .live {
                LiveActivityDeckPanelView()
                    .transition(.opacity)
            } else if items.isEmpty {
                emptyStateView
            } else if items.count <= 4 {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        AiQuotaCardView(
                            item: item,
                            showRemaining: showRemaining,
                            alertThreshold: Double(alertThreshold)
                        )
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            AiQuotaCardView(
                                item: item,
                                showRemaining: showRemaining,
                                alertThreshold: Double(alertThreshold)
                            )
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            Task {
                await manager.refreshNow(force: false)
                if manager.billingSummary == nil {
                    await manager.refreshBilling(forceRescan: false)
                }
            }
        }
    }

    private var emptyStateView: some View {
        HStack(spacing: 14) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Color.cyan.opacity(0.85))

            VStack(alignment: .leading, spacing: 3) {
                Text(manager.isRefreshing ? "正在探测本机 AI 额度…" : "暂未探测到可用 AI 额度")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                Text("支持 Claude / Codex / Antigravity / Gemini 应用 / Copilot / Cursor 自动发现，以及 DeepSeek / 智谱 / Kimi / MiniMax / 硅基流动 / 中转站接入")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            VStack(spacing: 5) {
                Button {
                    Task { await manager.refreshNow(force: true) }
                } label: {
                    Text(manager.isRefreshing ? "探测中…" : "立即探测")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 10)
                        .frame(height: 23)
                        .background(Capsule().fill(Color.cyan))
                }
                .buttonStyle(.plain)
                .disabled(manager.isRefreshing)

                Button {
                    SettingsWindowController.shared.showWindow(tab: "AiQuota")
                } label: {
                    Text("配置账号")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.055))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
                )
        )
    }
}

// MARK: - Phase 2 Total Billing Overview (Today / 30 Days / All-Time)

struct AiBillingPanelView: View {
    @ObservedObject var manager = AiQuotaManager.shared
    @State private var hoveredDay: AiBillingDailyBucket? = nil

    var body: some View {
        if let summary = manager.billingSummary {
            let totals = summary.totals(for: manager.billingPeriod)
            let days = summary.daily30
            let maxDaily = max(0.01, days.map(\.costUSD).max() ?? 0.01)

            HStack(spacing: 8) {
                // Left: Period Switcher + Total Spend + Tokens
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 3) {
                        ForEach(AiBillingPeriod.allCases) { p in
                            let sel = manager.billingPeriod == p
                            Button {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    manager.billingPeriod = p
                                }
                            } label: {
                                Text(p.title)
                                    .font(.system(size: 9.5, weight: sel ? .semibold : .medium))
                                    .foregroundStyle(sel ? Color.black : Color.white.opacity(0.72))
                                    .padding(.horizontal, 6.5)
                                    .frame(height: 18)
                                    .background(Capsule().fill(sel ? Color.cyan : Color.white.opacity(0.09)))
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 2)

                        Button {
                            manager.billingCurrencyCNY.toggle()
                        } label: {
                            Text(manager.billingCurrencyCNY ? "¥" : "$")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.92))
                                .frame(width: 20, height: 18)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .help("切换美元 ($) / 人民币 (¥) 实时汇率换算")
                    }

                    Spacer(minLength: 0)

                    Text(manager.formatBillingCost(totals.costUSD))
                        .font(.system(size: 23, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    HStack(spacing: 4) {
                        Text("\(manager.formatTokenCount(totals.tokens)) tokens")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.cyan.opacity(0.88))
                        Spacer(minLength: 2)
                        Button {
                            AiUsageStatisticsWindowController.shared.showWindow()
                        } label: {
                            Text("统计大窗 ↗")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.cyan)
                        }
                        .buttonStyle(.plain)
                        .help("打开完整 30 日热力图与用量统计窗口")
                    }
                    .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(width: 196, height: 104)
                .background(cardBg)

                // Middle: 30-Day Trend Bar Chart
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(hoveredDay == nil ? "近 30 日消耗趋势" : String(hoveredDay!.date.suffix(5)))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.78))
                        Spacer()
                        if let hd = hoveredDay {
                            Text("\(manager.formatBillingCost(hd.costUSD)) · \(manager.formatTokenCount(hd.tokens))")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color.cyan)
                        } else {
                            Text("悬停查看单日")
                                .font(.system(size: 8.5))
                                .foregroundStyle(Color.white.opacity(0.42))
                        }
                    }

                    GeometryReader { geo in
                        let barH = max(12, geo.size.height - 2)
                        HStack(alignment: .bottom, spacing: 2.5) {
                            ForEach(Array(days.enumerated()), id: \.element.id) { idx, bucket in
                                let ratio = bucket.costUSD > 0 ? max(0.08, min(1.0, bucket.costUSD / maxDaily)) : 0.03
                                let isToday = (idx == days.count - 1)
                                let isHov = hoveredDay?.id == bucket.id
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(
                                        isHov ? Color.white
                                        : (isToday ? Color.cyan : (bucket.costUSD > 0 ? Color.cyan.opacity(0.55) : Color.white.opacity(0.10)))
                                    )
                                    .frame(maxWidth: .infinity)
                                    .frame(height: max(2.5, barH * ratio))
                                    .contentShape(Rectangle())
                                    .preciseHover { over in
                                        hoveredDay = over ? bucket : (hoveredDay?.id == bucket.id ? nil : hoveredDay)
                                    }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .frame(height: 104)
                .background(cardBg)

                // Right: Provider Breakdown
                VStack(alignment: .leading, spacing: 6) {
                    Text("按厂商分布")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.72))

                    if totals.byProvider.isEmpty {
                        Spacer()
                        Text("该周期暂无本地记录")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.white.opacity(0.45))
                        Spacer()
                    } else {
                        let maxProv = max(0.001, totals.byProvider.first?.costUSD ?? 1.0)
                        ForEach(totals.byProvider.prefix(3)) { item in
                            let p = item.provider
                            let color = p?.brandColor ?? Color.cyan
                            let ratio = min(1.0, max(0.05, item.costUSD / maxProv))
                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(spacing: 4) {
                                    if let p {
                                        AiProviderIconView(provider: p, size: 10.5)
                                    }
                                    Text(p?.cardDisplayName ?? item.providerId)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Color.white.opacity(0.90))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(manager.formatBillingCost(item.costUSD, compact: true))
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Color.white.opacity(0.85))
                                }
                                GeometryReader { g in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.white.opacity(0.09))
                                        Capsule().fill(color).frame(width: max(4, g.size.width * ratio))
                                    }
                                }
                                .frame(height: 3.5)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(width: 176, height: 104)
                .background(cardBg)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(manager.isRefreshingBilling ? "正在扫描本机 Claude / Codex / Antigravity 历史账单…" : "暂无本地账单数据")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.78))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(cardBg)
            .onAppear {
                Task { await manager.refreshBilling(forceRescan: false) }
            }
        }
    }

    private var cardBg: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(IslandStyle.card)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.9)
            )
    }
}

// MARK: - Closed-Notch Low-Quota Alert Banner

struct AiQuotaClosedAlertBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    let alert: AiLowQuotaAlert

    var body: some View {
        let isRestored = alert.kind == .restored
        let accent = isRestored
            ? Color(red: 0.13, green: 0.77, blue: 0.37)
            : Color(red: 0.94, green: 0.27, blue: 0.27)
        let winPrefix = alert.windowLabel.isEmpty ? "" : "\(alert.windowLabel)"
        HStack(spacing: 7) {
            if let provider = AiQuotaProviderId(rawValue: alert.providerId) {
                AiProviderIconView(provider: provider, size: 13, tint: accent)
            }
            AiQuotaMiniRing(
                remainingPercent: Double(alert.remainingPercent),
                brandColor: accent,
                isLowWarning: !isRestored,
                size: 15
            )
            if isRestored {
                Text("\(alert.providerName) \(winPrefix)额度已回满 100%")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            } else {
                Text("\(alert.providerName) 仅剩 \(alert.remainingPercent)%")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                if !alert.resetHint.isEmpty {
                    Text("· \(alert.resetHint)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
    }
}

// MARK: - Closed-Notch Idle Mini Quota Rings Banner

struct AiQuotaIdleRingsBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    let items: [AiQuotaSnapshotItem]
    let alertThreshold: Double

    var body: some View {
        HStack(spacing: 7) {
            ForEach(items) { item in
                let brand = item.provider?.brandColor ?? Color.cyan
                let isLow = item.lowestRemainingPercent <= alertThreshold
                HStack(spacing: 3) {
                    AiQuotaMiniRing(
                        remainingPercent: item.lowestRemainingPercent,
                        brandColor: brand,
                        isLowWarning: isLow,
                        size: 14
                    )
                    Text("\(Int(round(item.lowestRemainingPercent)))%")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isLow ? Color(red: 0.96, green: 0.42, blue: 0.42) : Color.white.opacity(0.85))
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
    }
}

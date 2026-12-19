//
//  AiQuotaView.swift
//  boringNotch
//
//  Apple-battery-style circular AI Quota Dashboard embedded inside MediaDeckView,
//  plus closed-notch low-quota alert banner, optional idle mini rings, and Settings UI.
//  Features CodexBar-style crisp brand vector icons, Gemini Web App quota, and
//  Antigravity Gemini-only multi-account management.
//

import AppKit
import Defaults
import SwiftUI
import WebKit

// MARK: - CodexBar-Style Brand Vector Icon

struct AiProviderIconView: View {
    let provider: AiQuotaProviderId
    var size: CGFloat = 13
    var tint: Color? = nil

    var body: some View {
        Image(provider.iconAssetName)
            .renderingMode(.template)
            .interpolation(.high)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .foregroundStyle(tint ?? provider.brandColor)
    }
}

// MARK: - Apple Battery Style Dual Quota Ring

struct AiQuotaBatteryRing: View {
    let primaryProgress: Double // 0...1 (Always 5h session / balance / single window)
    let secondaryProgress: Double? // 0...1 (Always 7d weekly window, inner ring)
    let brandColor: Color
    let isPrimaryLow: Bool
    let isSecondaryLow: Bool
    let isAvailable: Bool
    let centerText: String
    var size: CGFloat = 58

    @State private var pulse: Bool = false

    private var coral: Color { Color(red: 0.94, green: 0.27, blue: 0.27) }

    private var outerRingColor: Color {
        if !isAvailable { return Color.white.opacity(0.25) }
        return isPrimaryLow ? coral : brandColor
    }

    private var innerRingColor: Color {
        if !isAvailable { return Color.white.opacity(0.20) }
        return isSecondaryLow ? coral : brandColor.opacity(0.78)
    }

    private var anyLowWarning: Bool {
        isAvailable && (isPrimaryLow || isSecondaryLow)
    }

    var body: some View {
        let clampedPrimary = min(1.0, max(0.0, primaryProgress))
        let innerSize = size - 14.5

        ZStack {
            if anyLowWarning {
                Circle()
                    .stroke(coral.opacity(pulse ? 0.34 : 0.08), lineWidth: 7)
                    .scaleEffect(pulse ? 1.07 : 0.98)
                    .blur(radius: 3)
                    .animation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true), value: pulse)
            }

            // Outer track (5-hour session window)
            Circle()
                .stroke(Color.white.opacity(0.12), lineWidth: 5.0)

            // Outer primary arc (ALWAYS 5h / primary)
            if isAvailable && clampedPrimary > 0.005 {
                Circle()
                    .trim(from: 0, to: CGFloat(clampedPrimary))
                    .stroke(outerRingColor, style: StrokeStyle(lineWidth: 5.0, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .shadow(color: outerRingColor.opacity(0.45), radius: 3)
                    .animation(.spring(response: 0.45, dampingFraction: 0.8), value: clampedPrimary)
            }

            // Inner concentric ring (ALWAYS 7-day weekly window when present)
            if let sec = secondaryProgress {
                let clampedSec = min(1.0, max(0.0, sec))
                Circle()
                    .stroke(Color.white.opacity(0.09), lineWidth: 2.8)
                    .frame(width: innerSize, height: innerSize)

                if isAvailable && clampedSec > 0.005 {
                    Circle()
                        .trim(from: 0, to: CGFloat(clampedSec))
                        .stroke(innerRingColor, style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: innerSize, height: innerSize)
                        .shadow(color: isSecondaryLow ? coral.opacity(0.45) : .clear, radius: 2)
                        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: clampedSec)
                }
            }

            Text(centerText)
                .font(.system(size: centerText.count >= 5 ? 10.5 : 12.0, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isAvailable ? (isPrimaryLow ? coral : Color.white) : Color.white.opacity(0.45))
                .lineLimit(1)
                .minimumScaleFactor(0.70)
                .padding(.horizontal, 6)
        }
        .frame(width: size, height: size)
        .onAppear {
            if anyLowWarning { pulse = true }
        }
        .onChange(of: anyLowWarning) { _, active in
            pulse = active
        }
    }
}

// MARK: - Closed-Notch Mini Ring (15pt)

struct AiQuotaMiniRing: View {
    let remainingPercent: Double
    let brandColor: Color
    let isLowWarning: Bool
    var size: CGFloat = 15

    var body: some View {
        let clamped = min(1.0, max(0.04, remainingPercent / 100.0))
        let strokeColor: Color = isLowWarning ? Color(red: 0.94, green: 0.27, blue: 0.27) : brandColor

        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.20), lineWidth: 2.0)
            Circle()
                .trim(from: 0, to: CGFloat(clamped))
                .stroke(strokeColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Single Provider Quota Card

struct AiQuotaCardView: View {
    let item: AiQuotaSnapshotItem
    let showRemaining: Bool
    let alertThreshold: Double

    var body: some View {
        let provider = item.provider
        let brand = provider?.brandColor ?? Color.cyan
        let title = item.cardTitle
        let coral = Color(red: 0.94, green: 0.27, blue: 0.27)
        let primaryLow = item.available && item.primaryRemainingPercent <= alertThreshold
        let secLowWarning = item.available && ((item.secondary?.remainingPercent ?? 100) <= alertThreshold)
        let lowWarning = primaryLow || secLowWarning

        let primaryRatio: Double = {
            guard item.available else { return 0 }
            let pct = showRemaining ? item.primaryRemainingPercent : (100.0 - item.primaryRemainingPercent)
            return pct / 100.0
        }()

        let secondaryRatio: Double? = {
            guard item.available, let sec = item.secondary else { return nil }
            let pct = showRemaining ? sec.remainingPercent : sec.usedPercent
            return pct / 100.0
        }()

        let resetSubtitle: String = {
            if item.cachedSince != nil { return "缓存 · 等待更新" }
            if !item.available {
                return item.statusMessage ?? "暂无数据"
            }
            if let sec = item.secondary,
               item.primaryRemainingPercent >= 99.5,
               sec.remainingPercent < 99.5 {
                let secText = sec.formattedResetCountdown()
                if !secText.isEmpty {
                    return "周 · \(secText)"
                }
            }
            if let text = item.primary?.formattedResetCountdown(), !text.isEmpty {
                return text
            }
            return item.planLabel ?? "实时监测中"
        }()

        let secondaryBadge: String? = {
            guard item.available, let sec = item.secondary else { return nil }
            let val = Int(round(showRemaining ? sec.remainingPercent : sec.usedPercent))
            return "周 \(val)%"
        }()

        let borderColor: Color = lowWarning
            ? coral.opacity(0.55)
            : Color.white.opacity(0.11)

        let tooltipText: String = {
            let base = provider?.displayName ?? item.providerId
            var header = base
            if let acc = item.accountLabel, !acc.isEmpty {
                header += " · \(acc)"
            }
            if item.available, let p = item.primary {
                var detail = "\n外环 \(p.label): \(Int(round(p.remainingPercent)))%"
                if let s = item.secondary {
                    detail += " | 内环 \(s.label): \(Int(round(s.remainingPercent)))%"
                }
                return header + detail
            }
            return header
        }()

        VStack(spacing: 3.5) {
            HStack(spacing: 4) {
                if let p = provider {
                    AiProviderIconView(provider: p, size: 12.5)
                }
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                if let secText = secondaryBadge {
                    Text(secText)
                        .font(.system(size: 8.5, weight: secLowWarning ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(secLowWarning ? Color(red: 0.96, green: 0.42, blue: 0.42) : Color.white.opacity(0.58))
                        .lineLimit(1)
                }
            }

            AiQuotaBatteryRing(
                primaryProgress: primaryRatio,
                secondaryProgress: secondaryRatio,
                brandColor: brand,
                isPrimaryLow: primaryLow,
                isSecondaryLow: secLowWarning,
                isAvailable: item.available,
                centerText: item.formattedCenterText(showRemaining: showRemaining),
                size: 58
            )

            Text(resetSubtitle)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(lowWarning ? Color(red: 0.96, green: 0.42, blue: 0.42) : Color.white.opacity(0.58))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(width: 148, height: 104)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(IslandStyle.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: lowWarning ? 1.15 : 0.9)
                )
        )
        .help(tooltipText)
    }
}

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

// MARK: - Native In-App WKWebView Login Sheet for Gemini App (Desktop / Web Shared Quota)

struct GeminiWebLoginSheet: View {
    let onCapturedCookie: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var statusText: String = "请登录与 Gemini 桌面端一致的 Google 账号，登录成功后将自动读取额度"
    @State private var isChecking: Bool = false
    @State private var triggerManualCheck: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AiProviderIconView(provider: .geminiWeb, size: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text("登录 Gemini Google 账号")
                        .font(.headline)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("我已登录，立即读取") {
                    triggerManualCheck += 1
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isChecking)

                Button("取消") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            GeminiWebViewRepresentable(
                triggerManualCheck: triggerManualCheck,
                onStatus: { msg in statusText = msg },
                onCookieReady: { cookieHeader in
                    onCapturedCookie(cookieHeader)
                    dismiss()
                }
            )
            .frame(minWidth: 540, minHeight: 580)
        }
        .frame(width: 560, height: 640)
    }
}

private struct GeminiWebViewRepresentable: NSViewRepresentable {
    let triggerManualCheck: Int
    let onStatus: (String) -> Void
    let onCookieReady: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onStatus: onStatus, onCookieReady: onCookieReady)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        // Standard Safari UA ensures Google Sign-In works reliably inside WKWebView
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        wv.navigationDelegate = context.coordinator
        context.coordinator.attach(webView: wv)
        if let url = URL(string: "https://gemini.google.com/usage") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        if triggerManualCheck != context.coordinator.lastManualCheck {
            context.coordinator.lastManualCheck = triggerManualCheck
            context.coordinator.inspectCookies(force: true)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onStatus: (String) -> Void
        let onCookieReady: (String) -> Void
        var lastManualCheck: Int = 0

        private weak var webView: WKWebView?
        private var pollTimer: Timer?
        private var finished = false

        init(onStatus: @escaping (String) -> Void, onCookieReady: @escaping (String) -> Void) {
            self.onStatus = onStatus
            self.onCookieReady = onCookieReady
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.inspectCookies(force: false)
            }
        }

        func stopPolling() {
            pollTimer?.invalidate()
            pollTimer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            inspectCookies(force: false)
        }

        func inspectCookies(force: Bool) {
            guard !finished, let wv = webView else { return }
            let host = wv.url?.host?.lowercased() ?? ""
            if !force && !host.contains("gemini.google.com") {
                return
            }

            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.finished else { return }
                let googleCookies = cookies.filter { c in
                    let d = c.domain.lowercased()
                    return d == "google.com" || d.hasSuffix(".google.com") || d == "gemini.google.com"
                }
                var map: [String: String] = [:]
                for c in googleCookies {
                    if map[c.name] == nil || c.domain.lowercased().contains("gemini.google.com") {
                        map[c.name] = c.value
                    }
                }
                let hasPsid = (map["__Secure-1PSID"]?.isEmpty == false)
                let hasSid = (map["SID"]?.isEmpty == false) || (map["__Secure-3PSID"]?.isEmpty == false)
                guard hasPsid && hasSid else {
                    if force {
                        DispatchQueue.main.async {
                            self.onStatus("尚未检测到登录态，请先完成 Google 账号登录")
                        }
                    }
                    return
                }
                let header = map.keys.sorted().compactMap { k -> String? in
                    guard let v = map[k], !v.isEmpty else { return nil }
                    return "\(k)=\(v)"
                }.joined(separator: "; ")

                self.finished = true
                DispatchQueue.main.async {
                    self.stopPolling()
                    self.onStatus("已获取登录态，正在读取配额…")
                    self.onCookieReady(header)
                }
            }
        }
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

// MARK: - Settings View ("AI 额度")

struct AiQuotaSettingsView: View {
    @ObservedObject var manager = AiQuotaManager.shared
    @Default(.aiQuotaEnabled) var aiQuotaEnabled
    @Default(.aiQuotaShowRemaining) var showRemaining
    @Default(.aiQuotaAlertEnabled) var alertEnabled
    @Default(.aiQuotaRestoredAlertEnabled) var restoredAlertEnabled
    @Default(.aiQuotaAlertThreshold) var alertThreshold
    @Default(.aiQuotaShowIdleMiniRings) var showIdleMiniRings
    @Default(.aiQuotaRefreshIntervalMinutes) var refreshInterval
    @Default(.aiEdgeHudEnabled) var edgeHudEnabled
    @Default(.aiEdgeHudStyle) var edgeHudStyle
    @Default(.aiEdgeHudSide) var edgeHudSide
    @Default(.aiEdgeHudShowPercent) var edgeHudShowPercent
    @Default(.aiEdgeHudShowAgents) var edgeHudShowAgents
    @Default(.aiEdgeHudHideInFullscreen) var edgeHudHideInFullscreen
    @Default(.aiEdgeHudSize) var edgeHudSize

    @State private var draftKeys: [String: String] = [:]
    @State private var draftBaseUrls: [String: String] = [:]
    @State private var renamingAccountKey: String? = nil
    @State private var renameDraft: String = ""
    @State private var showGeminiLoginSheet: Bool = false
    @State private var showManualCookieBox: Bool = false
    @State private var claudeOAuthSession: (verifier: String, state: String)? = nil
    @State private var claudeAuthCodeDraft: String = ""
    @State private var claudeAccountLabelDraft: String = ""
    @State private var manualAccountExpandedProvider: String? = nil
    @State private var manualAccountLabelDraft: String = ""
    @State private var manualAccountCredDraft: String = ""

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 额度仪表盘", isOn: $aiQuotaEnabled)
                Text("100% 灵屿内置独立采集（含今日 / 近30天 / 历史全部离线账单）。关闭后将彻底停止后台探测与网络请求，并自动隐藏视听控制台中的「AI 额度」页签。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("总开关")
            }

            if aiQuotaEnabled {
                Section {
                    Picker("圆环数值显示", selection: $showRemaining) {
                        Text("剩余电量 %（苹果电量风，推荐）").tag(true)
                        Text("已用比例 %").tag(false)
                    }

                    Picker("自动刷新间隔", selection: $refreshInterval) {
                        Text("每 2 分钟").tag(2)
                        Text("每 3 分钟（推荐）").tag(3)
                        Text("每 5 分钟").tag(5)
                        Text("每 10 分钟").tag(10)
                        Text("仅手动刷新").tag(0)
                    }

                    Toggle("低额度自动弹出收起态预警", isOn: $alertEnabled)

                    if alertEnabled {
                        Picker("低额度变红与预警阈值", selection: $alertThreshold) {
                            Text("剩余 ≤ 10%（推荐）").tag(10)
                            Text("剩余 ≤ 15%").tag(15)
                            Text("剩余 ≤ 20%").tag(20)
                            Text("剩余 ≤ 30%").tag(30)
                        }
                    }

                    Toggle("额度重置回满 100% 时轻量提醒", isOn: $restoredAlertEnabled)

                    Toggle("空闲收起态常驻迷你 AI 电量环", isOn: $showIdleMiniRings)

                    HStack {
                        if let last = manager.lastUpdated {
                            Text("上次更新：\(last.formatted(date: .omitted, time: .standard))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("尚未刷新")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("打开统计大窗") {
                            AiUsageStatisticsWindowController.shared.showWindow()
                        }
                        Button(manager.isRefreshing ? "刷新中…" : "立即刷新全部") {
                            Task { await manager.refreshNow(force: true) }
                        }
                        .disabled(manager.isRefreshing)
                    }
                } header: {
                    Text("显示与预警")
                }

                Section {
                    Toggle("启用屏幕贴边 AI HUD（独立悬浮条）", isOn: $edgeHudEnabled)
                    Text("将鼠标移到屏幕边缘即可查看额度、消耗趋势和 Agent 审批提醒。悬浮栏最多展示 12 项，完整列表可在 AI 额度页查看。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if edgeHudEnabled {
                        Picker("平时停靠形态", selection: $edgeHudStyle) {
                            ForEach(AiEdgeHudDisplayStyle.allCases) { style in
                                Text(style.title).tag(style.rawValue)
                            }
                        }

                        Picker("停靠屏幕边缘", selection: $edgeHudSide) {
                            ForEach(AiEdgeHudDockSide.allCases) { side in
                                Text(side.title).tag(side.rawValue)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("悬浮 HUD 尺寸")
                                .font(.callout.weight(.medium))
                            HStack(spacing: 10) {
                                ForEach(AiEdgeHudSizePreset.allCases) { preset in
                                    let ringSize: CGFloat = preset == .standard ? 16 : (preset == .large ? 20 : 24)
                                    let scaleLabel = String(format: "%.2f×", preset.scaleFactor)
                                    SettingsVisualOptionCard(
                                        title: preset.displayName,
                                        subtitle: scaleLabel,
                                        isSelected: edgeHudSize == preset,
                                        action: {
                                            withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                                edgeHudSize = preset
                                            }
                                        }
                                    ) {
                                        ZStack {
                                            Color(red: 0.06, green: 0.07, blue: 0.10)
                                            HStack(spacing: 6) {
                                                ForEach(0..<3, id: \.self) { idx in
                                                    Circle()
                                                        .stroke(idx == 0 ? Color.green : (idx == 1 ? Color.cyan : Color.orange), lineWidth: 2)
                                                        .frame(width: ringSize, height: ringSize)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)

                        Toggle("图标列优先显示百分比 / 余额数字", isOn: $edgeHudShowPercent)
                        Toggle("贴边同步显示 AI Agent 实时动态与审批卡片", isOn: $edgeHudShowAgents)
                        Toggle("全屏应用 / 视频时自动隐藏贴边 HUD", isOn: $edgeHudHideInFullscreen)
                    }
                } header: {
                    Text("屏幕贴边 AI HUD")
                }

                Section {
                    ForEach(manager.providerConfigs) { cfg in
                        if let provider = AiQuotaProviderId(rawValue: cfg.providerId) {
                            providerConfigRow(cfg: cfg, provider: provider)
                        }
                    }
                } header: {
                    Text("AI 平台与账号排序")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("AI 额度")
        .sheet(isPresented: $showGeminiLoginSheet) {
            GeminiWebLoginSheet { cookieHeader in
                draftKeys[AiQuotaProviderId.geminiWeb.rawValue] = cookieHeader
                manager.setApiKey(cookieHeader, for: AiQuotaProviderId.geminiWeb.rawValue)
                Task { await manager.testSingleProvider(AiQuotaProviderId.geminiWeb.rawValue) }
            }
        }
        .onAppear {
            for p in AiQuotaProviderId.allCases where p.requiresApiKey || p.supportsOptionalCookie || p.supportsOptionalToken {
                draftKeys[p.rawValue] = manager.getApiKey(for: p.rawValue)
            }
            for cfg in manager.providerConfigs {
                draftBaseUrls[cfg.providerId] = cfg.baseUrl ?? ""
            }
        }
    }

    @ViewBuilder
    private func providerConfigRow(cfg: AiQuotaProviderConfig, provider: AiQuotaProviderId) -> some View {
        let index = manager.providerConfigs.firstIndex(where: { $0.providerId == cfg.providerId }) ?? 0
        let totalCount = manager.providerConfigs.count
        let feedback = manager.lastTestFeedback[cfg.providerId]

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AiProviderIconView(provider: provider, size: 16)
                    .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(provider.displayName)
                            .font(.headline)
                        Text(provider.categoryLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Text(provider.setupHint)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        manager.moveProvider(cfg.providerId, delta: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .disabled(index == 0)

                    Button {
                        manager.moveProvider(cfg.providerId, delta: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .disabled(index >= totalCount - 1)
                }

                Toggle("", isOn: Binding(
                    get: { cfg.enabled },
                    set: { manager.setProviderEnabled(cfg.providerId, enabled: $0) }
                ))
                .labelsHidden()
            }

            if provider.supportsMultiAccount {
                multiAccountBox(for: provider)
            }

            if provider.supportsWebLogin {
                geminiWebLoginBox
            }

            if provider.requiresBaseUrl {
                HStack(spacing: 8) {
                    TextField("", text: Binding(
                        get: { draftBaseUrls[cfg.providerId] ?? cfg.baseUrl ?? "" },
                        set: { draftBaseUrls[cfg.providerId] = $0 }
                    ), prompt: Text("中转站 Base URL（如 https://api.example.com）"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    Button("保存地址") {
                        manager.setProviderBaseUrl(cfg.providerId, baseUrl: draftBaseUrls[cfg.providerId] ?? "")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()
                }
            }

            let showsKeyInput = provider.requiresApiKey || provider.supportsOptionalToken || (provider.supportsOptionalCookie && !provider.supportsWebLogin)
            let showsOptionsRow = provider.supportsRegion || provider.isBalanceBased

            if showsKeyInput {
                let placeholder: String = {
                    if provider == .cursor {
                        return "可选：留空自动读取本机 Cursor，或粘贴 Cookie"
                    } else if provider == .copilot {
                        return "可选：留空自动读取本机 Copilot / gh，或粘贴 GitHub Token"
                    } else if provider == .qwen {
                        return "粘贴阿里云百炼 API Key（留空自动读取 Qwen CLI）"
                    }
                    return "粘贴 \(provider.displayName) API Key"
                }()
                HStack(spacing: 8) {
                    SecureField("", text: Binding(
                        get: { draftKeys[cfg.providerId] ?? "" },
                        set: { draftKeys[cfg.providerId] = $0 }
                    ), prompt: Text(placeholder))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    Button("保存") {
                        if provider.requiresBaseUrl {
                            manager.setProviderBaseUrl(cfg.providerId, baseUrl: draftBaseUrls[cfg.providerId] ?? "")
                        }
                        manager.setApiKey(draftKeys[cfg.providerId] ?? "", for: cfg.providerId)
                        Task { await manager.testSingleProvider(cfg.providerId) }
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()

                    if !showsOptionsRow {
                        testConnectionButton(cfg: cfg, provider: provider)
                    }
                }
            }

            if showsOptionsRow || !showsKeyInput {
                let regionControl = HStack(spacing: 6) {
                    Text("区域")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Picker("", selection: Binding(
                        get: { cfg.region },
                        set: { manager.setProviderRegion(cfg.providerId, region: $0) }
                    )) {
                        Text("中国大陆 (.cn)").tag("cn")
                        Text("国际版 (Global)").tag("global")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                let budgetControl = HStack(spacing: 6) {
                    Text("满环参考")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    TextField("", value: Binding(
                        get: { cfg.budgetReference },
                        set: { manager.setProviderBudget(cfg.providerId, budget: $0) }
                    ), format: .number, prompt: Text("100"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        if provider.supportsRegion { regionControl }
                        if provider.isBalanceBased { budgetControl }
                        Spacer(minLength: 8)
                        testConnectionButton(cfg: cfg, provider: provider)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        if provider.supportsRegion { regionControl }
                        HStack(spacing: 10) {
                            if provider.isBalanceBased { budgetControl }
                            Spacer(minLength: 8)
                            testConnectionButton(cfg: cfg, provider: provider)
                        }
                    }
                }
            }
            if let fb = feedback {
                Text(fb)
                    .font(.caption)
                    .foregroundStyle(fb.contains("成功") || fb.contains("已添加") ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func testConnectionButton(cfg: AiQuotaProviderConfig, provider: AiQuotaProviderId) -> some View {
        Button("测试连接") {
            if provider.requiresBaseUrl {
                manager.setProviderBaseUrl(cfg.providerId, baseUrl: draftBaseUrls[cfg.providerId] ?? "")
            }
            if provider.requiresApiKey || provider.supportsOptionalToken || (provider.supportsOptionalCookie && !provider.supportsWebLogin) {
                manager.setApiKey(draftKeys[cfg.providerId] ?? "", for: cfg.providerId)
            }
            Task { await manager.testSingleProvider(cfg.providerId) }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder
    private func multiAccountBox(for provider: AiQuotaProviderId) -> some View {
        let pid = provider.rawValue
        let accounts = manager.accounts(for: pid)
        let isBusy = (pid == "antigravity" && manager.isLoggingInAntigravity) || (manager.loggingInProviderId == pid)

        VStack(alignment: .leading, spacing: 6) {
            if !accounts.isEmpty {
                ForEach(Array(accounts.enumerated()), id: \.element.id) { index, acct in
                    HStack(spacing: 8) {
                        Text("\(index + 1)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 15, height: 15)
                            .background(Circle().fill(provider.brandColor.opacity(0.85)))
                        let displayLabel = acct.label.trimmingCharacters(in: .whitespacesAndNewlines)
                        let shownName = displayLabel.isEmpty ? acct.email : displayLabel
                        Text(shownName)
                            .truncationMode(.middle)
                            .help(acct.email)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        let rowKey = "\(pid):\(acct.id)"
                        Button("改名") {
                            renameDraft = shownName
                            renamingAccountKey = rowKey
                        }
                        .fixedSize()
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .popover(isPresented: Binding(
                            get: { renamingAccountKey == rowKey },
                            set: { if !$0 && renamingAccountKey == rowKey { renamingAccountKey = nil } }
                        )) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("重命名账号备注")
                                    .font(.caption.weight(.semibold))
                                TextField("留空恢复原邮箱", text: $renameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 210)
                                    .onSubmit {
                                        manager.renameAccount(providerId: pid, accountId: acct.id, newLabel: renameDraft)
                                        renamingAccountKey = nil
                                    }
                                HStack {
                                    Spacer()
                                    Button("取消") { renamingAccountKey = nil }
                                    Button("保存") {
                                        manager.renameAccount(providerId: pid, accountId: acct.id, newLabel: renameDraft)
                                        renamingAccountKey = nil
                                    }
                                    .keyboardShortcut(.defaultAction)
                                }
                            }
                            .padding(12)
                        }
                        if accounts.count > 1 {
                            HStack(spacing: 2) {
                                Button {
                                    manager.moveAccount(providerId: pid, accountId: acct.id, delta: -1)
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 20, height: 20)
                                }
                                .buttonStyle(.borderless)
                                .disabled(index == 0)
                                .help("上移账号顺序（同步灵动岛、贴边 HUD 与桌面小组件）")

                                Button {
                                    manager.moveAccount(providerId: pid, accountId: acct.id, delta: 1)
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 20, height: 20)
                                }
                                .buttonStyle(.borderless)
                                .disabled(index == accounts.count - 1)
                                .help("下移账号顺序（同步灵动岛、贴边 HUD 与桌面小组件）")
                            }
                        }
                        Button("移除") {
                            manager.removeAccount(providerId: pid, accountId: acct.id)
                        }.fixedSize()
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                }
            }

            HStack(spacing: 8) {
                if provider.supportsBrowserOAuthLogin {
                    Button {
                        Task { await manager.addAccountViaOAuth(providerId: pid) }
                    } label: {
                        Label(
                            isBusy ? "等待浏览器授权…" : "登录添加账号",
                            systemImage: "plus.circle.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                if provider.supportsCodePasteOAuthLogin {
                    Button {
                        if let sess = manager.beginClaudeOAuthPKCE() {
                            claudeOAuthSession = sess
                            claudeAuthCodeDraft = ""
                            claudeAccountLabelDraft = ""
                        }
                    } label: {
                        Label(
                            isBusy ? "正在验证授权…" : "浏览器登录添加",
                            systemImage: "plus.circle.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                if provider.supportsLocalAccountImport {
                    Button {
                        Task { await manager.importLocalAccount(providerId: pid) }
                    } label: {
                        Label("导入本机账号", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                if provider.supportsManualAccountAdd {
                    Button {
                        if manualAccountExpandedProvider == pid {
                            manualAccountExpandedProvider = nil
                        } else {
                            manualAccountExpandedProvider = pid
                            manualAccountLabelDraft = ""
                            manualAccountCredDraft = ""
                        }
                    } label: {
                        Label(
                            manualAccountExpandedProvider == pid ? "收起手动添加" : "凭据添加",
                            systemImage: "key.fill"
                        )
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            if provider == .claude, let sess = claudeOAuthSession {
                VStack(alignment: .leading, spacing: 6) {
                    Text("在浏览器完成 Claude 登录后，复制页面上的授权码粘贴到下方：")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("", text: $claudeAccountLabelDraft, prompt: Text("账号备注（可选，如 work）"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        TextField("", text: $claudeAuthCodeDraft, prompt: Text("粘贴 Claude 页面返回的授权码（code#state）"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                        Button("确认绑定") {
                            let code = claudeAuthCodeDraft
                            let lbl = claudeAccountLabelDraft
                            Task {
                                let ok = await manager.completeClaudeOAuthPKCE(
                                    code: code,
                                    verifier: sess.verifier,
                                    state: sess.state,
                                    customLabel: lbl
                                )
                                if ok {
                                    claudeOAuthSession = nil
                                    claudeAuthCodeDraft = ""
                                    claudeAccountLabelDraft = ""
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(claudeAuthCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                        Button("取消") {
                            claudeOAuthSession = nil
                            claudeAuthCodeDraft = ""
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(provider.brandColor.opacity(0.08))
                )
            }

            if manualAccountExpandedProvider == pid {
                let credPlaceholder: String = {
                    switch provider {
                    case .copilot: return "粘贴 GitHub Token（gho_ / ghp_）"
                    case .cursor: return "粘贴 Cursor Cookie 或 WorkosCursorSessionToken"
                    case .codex: return "粘贴 auth.json 全文"
                    case .claude: return "粘贴 Claude OAuth Token 或 .credentials.json"
                    default: return "粘贴账号凭据"
                    }
                }()
                HStack(spacing: 6) {
                    TextField("", text: $manualAccountLabelDraft, prompt: Text("账号名 / 备注"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                    SecureField("", text: $manualAccountCredDraft, prompt: Text(credPlaceholder))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    Button("添加") {
                        let lbl = manualAccountLabelDraft
                        let cred = manualAccountCredDraft
                        manualAccountExpandedProvider = nil
                        manualAccountLabelDraft = ""
                        manualAccountCredDraft = ""
                        Task {
                            await manager.addManualAccount(providerId: pid, label: lbl, credential: cred)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(manualAccountCredDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.08))
                )
            }
        }
        .padding(.vertical, 2)
    }

    private var geminiWebLoginBox: some View {
        let savedCookie = manager.getApiKey(for: AiQuotaProviderId.geminiWeb.rawValue)
        let isLoggedIn = !savedCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    showGeminiLoginSheet = true
                } label: {
                    Label(
                        isLoggedIn ? "重新登录 Google 账号" : "一键登录 Google 账号",
                        systemImage: "person.badge.key.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if isLoggedIn {
                    Label("已保存登录态", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)

                    Spacer()

                    Button("退出登录") {
                        draftKeys[AiQuotaProviderId.geminiWeb.rawValue] = ""
                        manager.setApiKey("", for: AiQuotaProviderId.geminiWeb.rawValue)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.red)
                }
            }

            DisclosureGroup("手动粘贴 Cookie（可选）", isExpanded: $showManualCookieBox) {
                HStack(spacing: 8) {
                    SecureField("", text: Binding(
                        get: { draftKeys[AiQuotaProviderId.geminiWeb.rawValue] ?? "" },
                        set: { draftKeys[AiQuotaProviderId.geminiWeb.rawValue] = $0 }
                    ), prompt: Text("粘贴 gemini.google.com 的 Cookie 请求头"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    Button("保存") {
                        manager.setApiKey(draftKeys[AiQuotaProviderId.geminiWeb.rawValue] ?? "", for: AiQuotaProviderId.geminiWeb.rawValue)
                        Task { await manager.testSingleProvider(AiQuotaProviderId.geminiWeb.rawValue) }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

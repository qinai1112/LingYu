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

// MARK: - CodexBar-Style Brand Vector Icon

struct AiProviderIconView: View {
    let provider: AiQuotaProviderId
    var size: CGFloat = 13
    var tint: Color? = nil

    var body: some View {
        Image(provider.iconAssetName)
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .foregroundStyle(tint ?? provider.brandColor)
    }
}

// MARK: - Apple Battery Style Dual Quota Ring

struct AiQuotaBatteryRing: View {
    let primaryProgress: Double // 0...1
    let secondaryProgress: Double? // 0...1
    let brandColor: Color
    let isLowWarning: Bool
    let isAvailable: Bool
    let centerText: String
    var size: CGFloat = 52

    @State private var pulse: Bool = false

    private var ringColor: Color {
        if !isAvailable { return Color.white.opacity(0.25) }
        return isLowWarning ? Color(red: 0.94, green: 0.27, blue: 0.27) : brandColor
    }

    var body: some View {
        let clampedPrimary = min(1.0, max(0.0, primaryProgress))
        let innerSize = size - 13

        ZStack {
            if isAvailable && isLowWarning {
                Circle()
                    .stroke(ringColor.opacity(pulse ? 0.36 : 0.08), lineWidth: 7)
                    .scaleEffect(pulse ? 1.07 : 0.98)
                    .blur(radius: 3)
                    .animation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true), value: pulse)
            }

            // Outer track
            Circle()
                .stroke(Color.white.opacity(0.11), lineWidth: 4.5)

            // Outer primary arc
            if isAvailable && clampedPrimary > 0.005 {
                Circle()
                    .trim(from: 0, to: CGFloat(clampedPrimary))
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .shadow(color: ringColor.opacity(0.45), radius: 3)
                    .animation(.spring(response: 0.45, dampingFraction: 0.8), value: clampedPrimary)
            }

            // Optional inner secondary arc (7-day weekly window)
            if let sec = secondaryProgress {
                let clampedSec = min(1.0, max(0.0, sec))
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 2.2)
                    .frame(width: innerSize, height: innerSize)

                if isAvailable && clampedSec > 0.005 {
                    let secColor: Color = clampedSec <= 0.2 ? Color(red: 0.94, green: 0.27, blue: 0.27) : ringColor.opacity(0.72)
                    Circle()
                        .trim(from: 0, to: CGFloat(clampedSec))
                        .stroke(secColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: innerSize, height: innerSize)
                        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: clampedSec)
                }
            }

            Text(centerText)
                .font(.system(size: centerText.count >= 5 ? 10.5 : 12, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isAvailable ? (isLowWarning ? ringColor : Color.white) : Color.white.opacity(0.45))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .padding(.horizontal, 5)
        }
        .frame(width: size, height: size)
        .onAppear {
            if isAvailable && isLowWarning { pulse = true }
        }
        .onChange(of: isAvailable && isLowWarning) { _, active in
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
        let lowWarning = item.available && item.lowestRemainingPercent <= alertThreshold
        let secLowWarning = item.available && ((item.secondary?.remainingPercent ?? 100) <= alertThreshold)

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
            if !item.available {
                return item.statusMessage ?? "暂无数据"
            }
            // If 5h window is full while 7d window is constrained, show 7d reset hint
            if let sec = item.secondary,
               item.primaryRemainingPercent >= 99.5,
               sec.remainingPercent < 99.5 {
                let secText = sec.formattedResetCountdown()
                if !secText.isEmpty {
                    return "\(sec.label) · \(secText)"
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
            return "\(sec.label) \(val)%"
        }()

        let borderColor: Color = lowWarning
            ? coral.opacity(0.55)
            : Color.white.opacity(0.11)

        let tooltipText: String = {
            let base = provider?.displayName ?? item.providerId
            if let acc = item.accountLabel, !acc.isEmpty {
                return "\(base) · \(acc)"
            }
            return base
        }()

        VStack(spacing: 5) {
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
                isLowWarning: lowWarning,
                isAvailable: item.available,
                centerText: item.formattedCenterText(showRemaining: showRemaining),
                size: 50
            )

            Text(resetSubtitle)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(lowWarning ? Color(red: 0.96, green: 0.42, blue: 0.42) : Color.white.opacity(0.58))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(width: 144, height: 108)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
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
            if items.isEmpty {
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
                .scrollIndicators(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            Task {
                await manager.refreshNow(force: false)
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
                Text("支持 Claude / Codex / Antigravity(多账号) / Gemini 网页端自动发现，以及 DeepSeek / 智谱 GLM / Kimi / OpenRouter 接入")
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

// MARK: - Closed-Notch Low-Quota Alert Banner

struct AiQuotaClosedAlertBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    let alert: AiLowQuotaAlert

    var body: some View {
        let coral = Color(red: 0.94, green: 0.27, blue: 0.27)
        HStack(spacing: 7) {
            if let provider = AiQuotaProviderId(rawValue: alert.providerId) {
                AiProviderIconView(provider: provider, size: 13, tint: coral)
            }
            AiQuotaMiniRing(
                remainingPercent: Double(alert.remainingPercent),
                brandColor: coral,
                isLowWarning: true,
                size: 15
            )
            Text("\(alert.providerName) 仅剩 \(alert.remainingPercent)%")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(coral)
                .lineLimit(1)
            if !alert.resetHint.isEmpty {
                Text("· \(alert.resetHint)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .lineLimit(1)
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
    @Default(.aiQuotaAlertThreshold) var alertThreshold
    @Default(.aiQuotaShowIdleMiniRings) var showIdleMiniRings
    @Default(.aiQuotaRefreshIntervalMinutes) var refreshInterval

    @State private var draftKeys: [String: String] = [:]

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 额度仪表盘", isOn: $aiQuotaEnabled)
                Text("100% 灵屿内置独立采集，卸载 CodexBar 后完全不受影响。关闭后将彻底停止后台探测与网络请求，并自动隐藏视听控制台中的「AI 额度」页签。")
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
                            Text("剩余 ≤ 10%").tag(10)
                            Text("剩余 ≤ 15%").tag(15)
                            Text("剩余 ≤ 20%（推荐）").tag(20)
                            Text("剩余 ≤ 30%").tag(30)
                        }
                    }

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
                        Button(manager.isRefreshing ? "刷新中…" : "立即刷新全部") {
                            Task { await manager.refreshNow(force: true) }
                        }
                        .disabled(manager.isRefreshing)
                    }
                } header: {
                    Text("显示与预警")
                }

                Section {
                    ForEach(manager.providerConfigs) { cfg in
                        if let provider = AiQuotaProviderId(rawValue: cfg.providerId) {
                            providerConfigRow(cfg: cfg, provider: provider)
                        }
                    }
                } header: {
                    Text("AI 平台配置与排序（密钥与 OAuth 凭据均加密保存在系统钥匙串）")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            for p in AiQuotaProviderId.allCases where p.requiresApiKey || p.supportsOptionalCookie {
                draftKeys[p.rawValue] = manager.getApiKey(for: p.rawValue)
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
                antigravityAccountsBox
            }

            if provider.requiresApiKey || provider.supportsOptionalCookie {
                let placeholder = provider.supportsOptionalCookie
                    ? "可选：粘贴 gemini.google.com 的 Cookie（留空则自动读取浏览器）"
                    : "粘贴 \(provider.displayName) API Key"
                HStack(spacing: 8) {
                    SecureField(placeholder, text: Binding(
                        get: { draftKeys[cfg.providerId] ?? "" },
                        set: { draftKeys[cfg.providerId] = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)

                    Button("保存") {
                        manager.setApiKey(draftKeys[cfg.providerId] ?? "", for: cfg.providerId)
                        Task { await manager.testSingleProvider(cfg.providerId) }
                    }
                    .buttonStyle(.bordered)
                }
            }

            HStack(spacing: 10) {
                if provider.supportsRegion {
                    Picker("区域", selection: Binding(
                        get: { cfg.region },
                        set: { manager.setProviderRegion(cfg.providerId, region: $0) }
                    )) {
                        Text("中国大陆 (.cn)").tag("cn")
                        Text("国际版 (Global)").tag("global")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                }

                if provider.isBalanceBased {
                    HStack(spacing: 4) {
                        Text("满环参考:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("100", value: Binding(
                            get: { cfg.budgetReference },
                            set: { manager.setProviderBudget(cfg.providerId, budget: $0) }
                        ), format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 64)
                    }
                }

                Spacer()

                if let fb = feedback {
                    Text(fb)
                        .font(.caption)
                        .foregroundStyle(fb.contains("成功") || fb.contains("已添加") ? Color.green : Color.orange)
                        .lineLimit(1)
                }

                Button("测试连接") {
                    if provider.requiresApiKey || provider.supportsOptionalCookie {
                        manager.setApiKey(draftKeys[cfg.providerId] ?? "", for: cfg.providerId)
                    }
                    Task { await manager.testSingleProvider(cfg.providerId) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private var antigravityAccountsBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !manager.antigravityAccounts.isEmpty {
                ForEach(manager.antigravityAccounts) { acct in
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(AiQuotaProviderId.antigravity.brandColor)
                        Text(acct.email)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Button("移除") {
                            manager.removeAntigravityAccount(acct.id)
                        }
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
                Button {
                    Task { await manager.addAntigravityAccountViaOAuth() }
                } label: {
                    Label(
                        manager.isLoggingInAntigravity ? "等待浏览器授权…" : "登录添加账号",
                        systemImage: "plus.circle.fill"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(manager.isLoggingInAntigravity)

                Button {
                    Task { _ = await manager.importAntigravityFromCodexBar(silent: false) }
                } label: {
                    Label("从 CodexBar 导入", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

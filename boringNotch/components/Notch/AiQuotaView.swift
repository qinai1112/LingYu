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

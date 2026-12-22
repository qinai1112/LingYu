import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 8. Home System Pulse Telemetry Card (Zero-Subprocess CPU / Memory / Live Net Speed)

struct HomeSystemPulseWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var metrics = ClosedNotchMetricsSampler.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared

    private var isVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home && !displayMonitor.shouldPauseVisibleAnimations
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.11, blue: 0.16).opacity(0.95),
                    Color(red: 0.05, green: 0.07, blue: 0.10).opacity(0.97)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.24, green: 0.84, blue: 0.64))
                    Text("系统脉搏")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                    Circle()
                        .fill(Color(red: 0.24, green: 0.84, blue: 0.64))
                        .frame(width: 5, height: 5)
                }

                // Dual CPU / MEM rings
                HStack(spacing: 10) {
                    telemetryRing(
                        title: "CPU",
                        percent: metrics.cpuPercent,
                        tint: metrics.cpuPercent >= 80 ? .orange : Color(red: 0.24, green: 0.78, blue: 0.98)
                    )
                    telemetryRing(
                        title: "内存",
                        percent: metrics.memoryPercent,
                        tint: metrics.memoryPercent >= 85 ? .orange : Color(red: 0.66, green: 0.56, blue: 1.0)
                    )
                }
                .frame(maxWidth: .infinity)

                // Live compact network speed strip
                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Text("↑")
                            .foregroundStyle(Color(red: 0.98, green: 0.68, blue: 0.24))
                        Text(ClosedNotchMetricsSampler.formatCompactSpeed(metrics.uploadBytesPerSec))
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 2) {
                        Text("↓")
                            .foregroundStyle(Color(red: 0.24, green: 0.80, blue: 0.98))
                        Text(ClosedNotchMetricsSampler.formatCompactSpeed(metrics.downloadBytesPerSec))
                    }
                }
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.white.opacity(0.07)))
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.14),
                    lineWidth: 0.95
                )
        )
        .onAppear {
            metrics.updateDemand(isVisible: isVisible, needsNet: true, needsCpu: true, needsMem: true)
        }
        .onChange(of: isVisible) { _, visible in
            metrics.updateDemand(isVisible: visible, needsNet: true, needsCpu: true, needsMem: true)
        }
        .onDisappear {
            metrics.updateDemand(isVisible: false, needsNet: false, needsCpu: false, needsMem: false)
        }
    }

    private func telemetryRing(title: String, percent: Int, tint: Color) -> some View {
        let frac = max(0, min(1, Double(percent) / 100.0))
        return VStack(spacing: 2.5) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.10), lineWidth: 3.5)
                Circle()
                    .trim(from: 0, to: frac)
                    .stroke(tint, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(percent)%")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white)
            }
            .frame(width: 40, height: 40)
            Text(title)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
        }
        .frame(maxWidth: .infinity)
    }
}

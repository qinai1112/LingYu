import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 5. Home Clock Widget Card (Nook X Wide Saturn & Daylight Sky Layout)

struct HomeClockWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.homeClockSkin) private var clockSkin
    @Default(.notchExpandedSize) private var expandedSize

    private var isVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home
    }

    private static let starPositions: [(CGFloat, CGFloat, CGFloat, Double)] = [
        (0.14, 0.28, 1.5, 0.55), (0.38, 0.18, 1.2, 0.42), (0.56, 0.30, 1.8, 0.65),
        (0.24, 0.72, 1.2, 0.35), (0.64, 0.78, 1.5, 0.50), (0.86, 0.24, 1.4, 0.60),
        (0.48, 0.84, 1.1, 0.38), (0.76, 0.86, 1.3, 0.48)
    ]

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = isVisible ? context.date : Date()
            clockContent(for: now)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.13),
                    lineWidth: 0.95
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .onTapGesture {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                clockSkin = (clockSkin == .saturn) ? .sky : .saturn
            }
        }
        .help("点击切换星辰土星 / 晴空时钟外观")
    }

    private func clockContent(for date: Date) -> some View {
        let hour = Calendar.current.component(.hour, from: date)
        let isDaytime = hour >= 6 && hour < 18

        return ZStack(alignment: .topLeading) {
            if clockSkin == .saturn {
                LinearGradient(
                    colors: [
                        Color(red: 0.06, green: 0.06, blue: 0.16),
                        Color(red: 0.03, green: 0.04, blue: 0.09)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Subtle static starfield dots
                GeometryReader { g in
                    ForEach(Array(Self.starPositions.enumerated()), id: \.offset) { _, star in
                        Circle()
                            .fill(Color.white.opacity(star.3))
                            .frame(width: star.2, height: star.2)
                            .position(x: g.size.width * star.0, y: g.size.height * star.1)
                    }
                }
                .allowsHitTesting(false)

                // Ringed Saturn glowing on the right half (responsive trailing anchor for all notch sizes)
                HStack {
                    Spacer(minLength: 0)
                    let saturnScale: CGFloat = expandedSize == .standard ? 1.0 : (expandedSize == .large ? 1.16 : 1.32)
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [Color(red: 0.99, green: 0.82, blue: 0.54).opacity(0.28), .clear],
                                    center: .center,
                                    startRadius: 6,
                                    endRadius: 42 * saturnScale
                                )
                            )
                            .frame(width: 82 * saturnScale, height: 82 * saturnScale)
                        Ellipse()
                            .stroke(
                                LinearGradient(
                                    colors: [Color.amberGold.opacity(0.78), Color.white.opacity(0.22)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                lineWidth: 2.4
                            )
                            .frame(width: 82 * saturnScale, height: 22 * saturnScale)
                            .rotationEffect(.degrees(-20))
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        Color(red: 0.99, green: 0.84, blue: 0.58),
                                        Color(red: 0.72, green: 0.46, blue: 0.28),
                                        Color(red: 0.32, green: 0.20, blue: 0.16)
                                    ],
                                    center: .topLeading,
                                    startRadius: 2,
                                    endRadius: 30 * saturnScale
                                )
                            )
                            .frame(width: 38 * saturnScale, height: 38 * saturnScale)
                            .shadow(color: Color(red: 0.98, green: 0.78, blue: 0.42).opacity(0.38), radius: 12)
                    }
                    .padding(.trailing, expandedSize == .standard ? 4 : 10)
                    .padding(.top, expandedSize == .standard ? 20 : 28)
                }
            } else {
                LinearGradient(
                    colors: isDaytime
                        ? [Color(red: 0.22, green: 0.54, blue: 0.88), Color(red: 0.46, green: 0.64, blue: 0.78)]
                        : [Color(red: 0.08, green: 0.14, blue: 0.34), Color(red: 0.04, green: 0.06, blue: 0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                HStack {
                    Spacer(minLength: 0)
                    let orbSize: CGFloat = expandedSize == .standard ? 72 : (expandedSize == .large ? 86 : 100)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: isDaytime
                                    ? [Color(red: 1.0, green: 0.93, blue: 0.66), Color(red: 1.0, green: 0.88, blue: 0.52).opacity(0.25), .clear]
                                    : [Color(red: 0.88, green: 0.92, blue: 1.0).opacity(0.82), Color.clear],
                                center: .center,
                                startRadius: 4,
                                endRadius: orbSize * 0.5
                            )
                        )
                        .frame(width: orbSize, height: orbSize)
                        .padding(.trailing, expandedSize == .standard ? 6 : 12)
                        .padding(.top, 12)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                // Top row: Gregorian Date + Weekday (left) & Lunar Calendar (right) — aligned at 11pt!
                HStack(spacing: 4) {
                    Text("\(Self.dateFormatter.string(from: date)) \(Self.weekdayFormatter.string(from: date))")
                        .font(.system(size: expandedSize == .standard ? 10.5 : (expandedSize == .large ? 11.5 : 12.5), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.lunarDateString(from: date))
                        .font(.system(size: expandedSize == .standard ? 10 : (expandedSize == .large ? 11 : 12), weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Text(Self.timeFormatter.string(from: date))
                    .font(.system(size: expandedSize == .standard ? 38 : (expandedSize == .large ? 44 : 52), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                HStack(spacing: 5) {
                    Image(systemName: clockSkin == .saturn ? "sparkles" : (isDaytime ? "sun.max.fill" : "moon.stars.fill"))
                        .font(.system(size: expandedSize == .standard ? 9.5 : 10.5, weight: .semibold))
                        .foregroundStyle(clockSkin == .saturn ? Color.amberGold : .white.opacity(0.85))
                    Text(clockSkin == .saturn ? "星辰模式" : (isDaytime ? "晴朗白昼" : "静谧夜空"))
                        .font(.system(size: expandedSize == .standard ? 9.5 : 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                }
            }
            .padding(expandedSize == .standard ? 11 : 13)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "EEE"
        return f
    }()

    private static let lunarMonths = ["正月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "冬月", "腊月"]
    private static let lunarDays = [
        "初一", "初二", "初三", "初四", "初五", "初六", "初七", "初八", "初九", "初十",
        "十一", "十二", "十三", "十四", "十五", "十六", "十七", "十八", "十九", "二十",
        "廿一", "廿二", "廿三", "廿四", "廿五", "廿六", "廿七", "廿八", "廿九", "三十"
    ]

    private static func lunarDateString(from date: Date) -> String {
        let cal = Calendar(identifier: .chinese)
        let comps = cal.dateComponents([.month, .day], from: date)
        let mIdx = (comps.month ?? 1) - 1
        let dIdx = (comps.day ?? 1) - 1
        let m = lunarMonths.indices.contains(mIdx) ? lunarMonths[mIdx] : ""
        let d = lunarDays.indices.contains(dIdx) ? lunarDays[dIdx] : ""
        return "\(m)\(d)"
    }
}

extension Color {
    static let amberGold = Color(red: 0.98, green: 0.78, blue: 0.42)
}

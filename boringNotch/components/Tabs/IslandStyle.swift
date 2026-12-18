import Defaults
import SwiftUI

/// Layered iOS 26 Liquid Glass surfaces & concentric geometry for the expanded island.
enum IslandStyle {
    static let shell = Color(red: 0.055, green: 0.062, blue: 0.082)
    static let card = Color.white.opacity(0.075)
    static let inset = Color.white.opacity(0.048)
    static let raised = Color.white.opacity(0.135)
    static let hairline = Color.white.opacity(0.16)
    static let secondary = Color.white.opacity(0.68)
    static let selected = Color.white.opacity(0.18)
    static let cyan = Color(red: 0.22, green: 0.78, blue: 1.0)
    static let mint = Color(red: 0.24, green: 0.86, blue: 0.58)
    static var radius: CGFloat { Defaults[.notchExpandedSize].cardCornerRadius }
    static var controlRadius: CGFloat { Defaults[.notchExpandedSize].innerControlCornerRadius }
    static let stroke: CGFloat = 0.85

    /// 45° diagonal Fresnel specular highlight simulating curved Liquid Glass edges.
    static func liquidGlassBorder(
        topLeadingOpacity: Double = 0.30,
        midOpacity: Double = 0.05,
        bottomTrailingOpacity: Double = 0.14
    ) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(topLeadingOpacity), location: 0.0),
                .init(color: Color.white.opacity(midOpacity), location: 0.45),
                .init(color: Color.white.opacity(midOpacity * 0.7), location: 0.68),
                .init(color: Color.white.opacity(bottomTrailingOpacity), location: 1.0)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

extension View {
    /// Non-interactive layered iOS Liquid Glass card surface preserving drag targets and hit areas.
    func islandSurface(_ fill: Color = IslandStyle.card, radius: CGFloat = IslandStyle.radius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(fill)
                .overlay(
                    shape.strokeBorder(
                        IslandStyle.liquidGlassBorder(
                            topLeadingOpacity: 0.26,
                            midOpacity: 0.04,
                            bottomTrailingOpacity: 0.12
                        ),
                        lineWidth: IslandStyle.stroke
                    )
                )
                .allowsHitTesting(false)
        }
    }
}

/// iOS / macOS Sequoia-style visual thumbnail card picker for Settings options.
struct SettingsVisualOptionCard<Preview: View>: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let preview: () -> Preview

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                preview()
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7)
                    )

                VStack(spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .regular, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(isHovered ? 0.05 : 0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(isHovered ? 0.16 : 0.09),
                        lineWidth: isSelected ? 1.6 : 0.85
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.015 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

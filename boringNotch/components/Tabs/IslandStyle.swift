import SwiftUI

/// Surfaces for the expanded island only. The closed notch blends into the hardware cutout.
enum IslandStyle {
    static let shell = Color(red: 0.060, green: 0.060, blue: 0.070)
    static let card = Color(red: 0.119, green: 0.119, blue: 0.134)
    static let inset = Color(red: 0.098, green: 0.098, blue: 0.115)
    static let raised = Color(red: 0.165, green: 0.165, blue: 0.185)
    static let hairline = Color.white.opacity(0.145)
    static let secondary = Color.white.opacity(0.68)
    static let selected = Color.white.opacity(0.17)
    static let cyan = Color(red: 0.18, green: 0.87, blue: 1)
    static let mint = Color(red: 0.25, green: 0.88, blue: 0.57)
    static let radius: CGFloat = 12
    static let stroke: CGFloat = 0.75
}

extension View {
    /// Non-interactive decoration preserves drag targets and existing hit areas.
    func islandSurface(_ fill: Color = IslandStyle.card, radius: CGFloat = IslandStyle.radius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(fill)
                .overlay(shape.strokeBorder(IslandStyle.hairline, lineWidth: IslandStyle.stroke))
                .allowsHitTesting(false)
        }
    }
}

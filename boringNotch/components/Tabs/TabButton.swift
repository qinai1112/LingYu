//
//  TabButton.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-24.
//

import SwiftUI

struct TabButton: View {
    let label: String
    let icon: String
    let selected: Bool
    var showLabel: Bool = false
    var expandLabelOnHover: Bool = false
    var compact: Bool = false
    var badgeCount: Int = 0
    var isLiveIndicator: Bool = false
    var liveIndicatorColor: Color = .green
    let onClick: () -> Void
    @State private var isHovered = false

    private var shouldRenderLabel: Bool {
        if expandLabelOnHover {
            // Only the active tab expands its text label so hovering across tabs never shifts layout or ghosts text.
            return selected
        }
        return showLabel
    }

    var body: some View {
        Button(action: onClick) {
            HStack(spacing: shouldRenderLabel ? (compact ? 2.5 : 3.5) : 0) {
                Image(systemName: icon)
                    .font(.system(size: expandLabelOnHover ? 12.5 : (showLabel ? 11 : 13), weight: selected ? .semibold : .medium))
                    .symbolRenderingMode(.hierarchical)
                if shouldRenderLabel {
                    Text(label)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium, design: .rounded))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .transition(.identity)
                }
                if isLiveIndicator {
                    Circle()
                        .fill(liveIndicatorColor)
                        .frame(width: 5, height: 5)
                        .padding(.leading, shouldRenderLabel ? 1 : 3)
                }
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(selected ? .white.opacity(0.9) : .gray)
                        .padding(.leading, 2)
                }
            }
            .padding(.horizontal, shouldRenderLabel ? (compact ? 6.5 : 8.5) : (expandLabelOnHover ? 8.0 : 10.0))
            .frame(minWidth: expandLabelOnHover && !shouldRenderLabel ? 29 : nil)
            .frame(height: 25)
            .clipped()
            .background {
                if isHovered && !selected {
                    Capsule().fill(Color.white.opacity(0.11))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.95))
        .preciseHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .help(label)
    }
}

#Preview {
    TabButton(label: "Home", icon: "tray.fill", selected: true) {
        print("Tapped")
    }
}

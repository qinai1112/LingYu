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
    var compact: Bool = false
    var badgeCount: Int = 0
    var isLiveIndicator: Bool = false
    var liveIndicatorColor: Color = .green
    let onClick: () -> Void
    @State private var isHovered = false
    
    var body: some View {
        Button(action: onClick) {
            HStack(spacing: showLabel ? (compact ? 2 : 3) : 4) {
                Image(systemName: icon)
                    .font(.system(size: showLabel ? (compact ? 10.5 : 11) : 13, weight: .medium))
                if showLabel {
                    Text(label)
                        .font(.system(size: compact ? 10.5 : 11, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if isLiveIndicator {
                    Circle()
                        .fill(liveIndicatorColor)
                        .frame(width: 5, height: 5)
                }
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(selected ? .white.opacity(0.9) : .gray)
                }
            }
            .padding(.horizontal, showLabel ? (compact ? 3.5 : 5.0) : 10)
            .frame(height: 26)
            .background {
                if isHovered && !selected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.08))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.95))
        .preciseHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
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

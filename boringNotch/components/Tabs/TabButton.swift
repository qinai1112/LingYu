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
    var badgeCount: Int = 0
    let onClick: () -> Void
    
    var body: some View {
        Button(action: onClick) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: showLabel ? 11.5 : 13, weight: .medium))
                if showLabel {
                    Text(label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(selected ? .white.opacity(0.9) : .gray)
                }
            }
            .padding(.horizontal, showLabel ? 9 : 10)
            .frame(height: 26)
            .contentShape(Capsule())
        }
        .buttonStyle(PlainButtonStyle())
        .help(label)
    }
}

#Preview {
    TabButton(label: "Home", icon: "tray.fill", selected: true) {
        print("Tapped")
    }
}

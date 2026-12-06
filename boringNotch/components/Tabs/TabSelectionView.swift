//
//  TabSelectionView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-25.
//

import SwiftUI

struct TabModel: Identifiable {
    let id = UUID()
    let label: String
    let icon: String
    let view: NotchViews
}

let tabs = [
    TabModel(label: "首页", icon: "house.fill", view: .home),
    TabModel(label: "暂存架", icon: "tray.fill", view: .shelf),
    TabModel(label: "截图", icon: "camera.viewfinder", view: .screenshots),
    TabModel(label: "翻译", icon: "globe", view: .translation),
    TabModel(label: "剪贴板", icon: "doc.on.clipboard.fill", view: .clipboard),
    TabModel(label: "计算", icon: "plus.forwardslash.minus", view: .calculator),
    TabModel(label: "转换", icon: "arrow.triangle.2.circlepath", view: .converter)
]

struct TabSelectionView: View {
    var showLabels: Bool = false
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var screenshotManager = ScreenshotManager.shared
    @Namespace var animation
    var body: some View {
        HStack(spacing: showLabels ? 2 : 0) {
            ForEach(tabs) { tab in
                    TabButton(
                        label: tab.label,
                        icon: tab.icon,
                        selected: coordinator.currentView == tab.view,
                        showLabel: showLabels,
                        badgeCount: tab.view == .screenshots ? screenshotManager.items.count : 0
                    ) {
                        withAnimation(.smooth) {
                            coordinator.currentView = tab.view
                        }
                    }
                    .frame(height: 26)
                    .foregroundStyle(tab.view == coordinator.currentView ? .white : .gray)
                    .background {
                        if tab.view == coordinator.currentView {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                        } else {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                                .hidden()
                        }
                    }
            }
        }
        .clipShape(Capsule())
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}

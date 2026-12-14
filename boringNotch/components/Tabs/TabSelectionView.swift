//
//  TabSelectionView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-25.
//

import SwiftUI
import UniformTypeIdentifiers

struct TabModel: Identifiable {
    let id = UUID()
    let label: String
    let icon: String
    let view: NotchViews
}

let tabs = [
    TabModel(label: "首页", icon: "house.fill", view: .home),
    TabModel(label: "暂存架", icon: "tray.fill", view: .shelf),
    TabModel(label: "截录", icon: "camera.viewfinder", view: .screenshots),
    TabModel(label: "翻译", icon: "globe", view: .translation),
    TabModel(label: "剪贴板", icon: "doc.on.clipboard.fill", view: .clipboard),
    TabModel(label: "计算", icon: "plus.forwardslash.minus", view: .calculator),
    TabModel(label: "转换", icon: "arrow.triangle.2.circlepath", view: .converter),
    TabModel(label: "快传", icon: "wifi", view: .transfer)
]

struct TabSelectionView: View {
    var showLabels: Bool = false
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var screenshotManager = ScreenshotManager.shared
    @ObservedObject var recorderManager = ScreenRecorderManager.shared
    @ObservedObject var transferManager = QuickTransferManager.shared
    @ObservedObject var archiveManager = ArchiveManager.shared
    @ObservedObject var timerManager = TimerManager.shared
    @Namespace var animation
    var body: some View {
        HStack(spacing: showLabels ? 1.5 : 0) {
            ForEach(tabs) { tab in
                tabItemView(for: tab)
            }
        }
        .clipShape(Capsule())
    }

    private func isLive(for tab: TabModel) -> Bool {
        (tab.view == .transfer && transferManager.isRunning)
            || (tab.view == .screenshots && recorderManager.isActiveRecording)
            || (tab.view == .converter && archiveManager.isBusy)
            || (tab.view == .calculator && timerManager.hasActiveTimer)
    }

    private func liveColor(for tab: TabModel) -> Color {
        if tab.view == .screenshots { return .red }
        if tab.view == .converter { return .cyan }
        if tab.view == .calculator { return timerManager.tabIndicatorColor }
        return .green
    }

    @ViewBuilder
    private func tabItemView(for tab: TabModel) -> some View {
        let isSelected = coordinator.currentView == tab.view
        let badge = tab.view == .screenshots ? (screenshotManager.items.count + recorderManager.items.count) : 0

        TabButton(
            label: tab.label,
            icon: tab.icon,
            selected: isSelected,
            showLabel: showLabels,
            badgeCount: badge,
            isLiveIndicator: isLive(for: tab),
            liveIndicatorColor: liveColor(for: tab)
        ) {
            if tab.view != .converter {
                archiveManager.releaseKeyboardFocus()
            }
            if tab.view != .calculator {
                TimerManager.shared.releaseKeyboardFocus()
            }
            if tab.view != .clipboard {
                QuickNotesManager.shared.wantsKeyboardFocus = false
            }
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                coordinator.currentView = tab.view
            }
        }
        .frame(height: 26)
        .foregroundStyle(isSelected ? .white : .gray)
        .background {
            if isSelected {
                Capsule()
                    .fill(Color(nsColor: .secondarySystemFill))
                    .matchedGeometryEffect(id: "capsule", in: animation)
            }
        }
        .conditionalModifier(tab.view == .shelf || tab.view == .converter || tab.view == .transfer) { view in
            view.onDrop(
                of: [.fileURL, .url, .utf8PlainText, .plainText, .image, .item, .data],
                delegate: TabSpringLoadDropDelegate(targetView: tab.view, vm: vm)
            )
        }
    }
}

private struct TabSpringLoadDropDelegate: DropDelegate {
    let targetView: NotchViews
    let vm: BoringViewModel

    func validateDrop(info: DropInfo) -> Bool {
        true
    }

    private func activateSpringHover() {
        Task { @MainActor in
            vm.dropZoneTargeting = true
            if BoringViewCoordinator.shared.currentView != targetView {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    BoringViewCoordinator.shared.currentView = targetView
                }
            }
        }
    }

    func dropEntered(info: DropInfo) {
        activateSpringHover()
    }

    func dropExited(info: DropInfo) {
        Task { @MainActor in
            vm.dropZoneTargeting = false
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        activateSpringHover()
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            vm.dropZoneTargeting = false
            vm.dropEvent = true
            withAnimation(.smooth) {
                BoringViewCoordinator.shared.currentView = targetView
            }
            if targetView == .converter {
                _ = FileConverterManager.shared.handleDroppedProviders(providers)
            } else if targetView == .transfer {
                _ = QuickTransferManager.shared.handleDroppedProviders(providers)
            } else if targetView == .shelf {
                ShelfStateViewModel.shared.load(providers)
            }
        }
        return true
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}

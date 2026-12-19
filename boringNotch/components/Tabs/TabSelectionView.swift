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
    TabModel(label: "首页", icon: "house", view: .home),
    TabModel(label: "暂存架", icon: "square.stack.3d.up", view: .shelf),
    TabModel(label: "截录", icon: "camera.viewfinder", view: .screenshots),
    TabModel(label: "翻译", icon: "globe", view: .translation),
    TabModel(label: "剪贴板", icon: "doc.on.clipboard", view: .clipboard),
    TabModel(label: "计算", icon: "plus.forwardslash.minus", view: .calculator),
    TabModel(label: "转换", icon: "arrow.triangle.2.circlepath", view: .converter),
    TabModel(label: "快传", icon: "paperplane", view: .transfer)
]

struct TabSelectionView: View {
    var showLabels: Bool = false
    var minimalStyle: Bool = false
    var compact: Bool = false
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var screenshotManager = ScreenshotManager.shared
    @ObservedObject var recorderManager = ScreenRecorderManager.shared
    @ObservedObject var transferManager = QuickTransferManager.shared
    @ObservedObject var archiveManager = ArchiveManager.shared
    @ObservedObject var timerManager = TimerManager.shared
    @Namespace var animation
    @AppStorage("island.order") private var order = ""
    @AppStorage("island.hidden") private var hidden = ""
    var body: some View {
        HStack(spacing: minimalStyle ? 2.0 : (showLabels ? (compact ? 1.0 : 1.5) : 0)) {
            let sorted = IslandTabs.ordered(order)
            let keys = Set(hidden.split(separator:",").map(String.init))
            ForEach(sorted.filter { !keys.contains($0.view.rawValue) }) { tab in
                tabItemView(for: tab)
            }
            if !keys.isEmpty {
                Menu {
                    ForEach(sorted.filter { keys.contains($0.view.rawValue) }) { t in
                        Button { vm.releaseAllKeyboardFocus(); coordinator.currentView = t.view } label: {
                            Label(t.label,systemImage:t.icon)
                        }
                    }
                    Divider()
                    Button("自定义顶部功能…") { SettingsWindowController.shared.showWindow(tab:"Tabs") }
                } label: {
                    Image(systemName:"ellipsis.circle").foregroundStyle(keys.contains(coordinator.currentView.rawValue) ? Color.mint : Color.secondary)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多")
            }
        }
        .padding(minimalStyle ? 2 : 0)
        .background {
            if minimalStyle {
                Capsule()
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.20, midOpacity: 0.04, bottomTrailingOpacity: 0.10),
                                lineWidth: 0.75
                            )
                    )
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

        TabButton(
            label: tab.label,
            icon: tab.icon,
            selected: isSelected,
            showLabel: showLabels,
            expandLabelOnHover: minimalStyle,
            compact: compact,
            badgeCount: 0,
            isLiveIndicator: isLive(for: tab),
            liveIndicatorColor: liveColor(for: tab)
        ) {
            if tab.view != .home && NotchInteractionCoordinator.shared.isHomeEditMode {
                NotchInteractionCoordinator.shared.setHomeEditMode(false)
            }
            if coordinator.currentView != tab.view {
                vm.releaseAllKeyboardFocus()
                NotchInteractionCoordinator.shared.setLock(.textSelection, active: false)
                NotchInteractionCoordinator.shared.setLock(.scrolling, active: false)
            }
            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                coordinator.currentView = tab.view
            }
        }
        .frame(height: 25)
        .foregroundStyle(isSelected ? Color.white : IslandStyle.secondary)
        .background {
            if isSelected {
                Capsule()
                    .fill(minimalStyle ? Color.white.opacity(0.18) : IslandStyle.selected)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.36, midOpacity: 0.08, bottomTrailingOpacity: 0.16),
                                lineWidth: 0.85
                            )
                    )
                    .shadow(color: Color.black.opacity(0.24), radius: 4, y: 1.5)
                    .matchedGeometryEffect(id: "capsule", in: animation)
            }
        }
        .conditionalModifier(tab.view == .shelf || tab.view == .converter || tab.view == .transfer) { view in
            view
                .background(
                    ScreenAnchorView { anchorView in
                        TabDragSpringRouter.shared.register(anchorView, for: tab.view)
                    }
                )
                .onDrop(
                    of: [.fileURL, .url, .utf8PlainText, .plainText, .image, .item, .data],
                    delegate: TabSpringLoadDropDelegate(targetView: tab.view, vm: vm)
                )
        }
    }
}

/// Live coordinate-based spring-load router for top tab pills during both internal
/// (`NSDraggingSource.draggingSession(_:movedTo:)`) and external drags.
/// Compensates for macOS 15/26 SwiftUI child `.onDrop` pills being bypassed when a parent `.onDrop` exists.
@MainActor
final class TabDragSpringRouter {
    static let shared = TabDragSpringRouter()

    private final class WeakViewBox {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    private var anchors: [NotchViews: WeakViewBox] = [:]

    private init() {}

    func register(_ view: NSView, for tab: NotchViews) {
        anchors[tab] = WeakViewBox(view)
    }

    func tab(atScreenPoint pt: NSPoint) -> NotchViews? {
        for (tab, box) in anchors {
            guard let view = box.view, let win = view.window, win.isVisible else { continue }
            let rectInWin = view.convert(view.bounds, to: nil)
            let screenRect = win.convertToScreen(rectInWin).insetBy(dx: -4, dy: -6)
            if screenRect.contains(pt) {
                return tab
            }
        }
        return nil
    }

    func handleDragMoved(to screenPoint: NSPoint) {
        if let target = tab(atScreenPoint: screenPoint),
           SharingStateManager.shouldAcceptDrop(forTarget: target) {
            if BoringViewCoordinator.shared.currentView != target {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                    BoringViewCoordinator.shared.currentView = target
                }
            }
            return
        }

        if BoringViewCoordinator.shared.currentView == .converter {
            FileConverterManager.shared.handleDragScreenLocation(screenPoint)
        }
    }
}

private struct TabSpringLoadDropDelegate: DropDelegate {
    let targetView: NotchViews
    let vm: BoringViewModel

    private var acceptsCurrentDrag: Bool {
        SharingStateManager.shouldAcceptDrop(forTarget: targetView)
    }

    func validateDrop(info: DropInfo) -> Bool {
        acceptsCurrentDrag
    }

    private func activateSpringHover() {
        guard acceptsCurrentDrag else { return }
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
        guard acceptsCurrentDrag else { return }
        activateSpringHover()
    }

    func dropExited(info: DropInfo) {
        Task { @MainActor in
            vm.dropZoneTargeting = false
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard acceptsCurrentDrag else {
            return DropProposal(operation: .cancel)
        }
        activateSpringHover()
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard acceptsCurrentDrag else { return false }
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        if SharingStateManager.isInternalFileDragActive {
            SharingStateManager.internalDropConsumedInternally = true
        }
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
                BoringViewCoordinator.shared.confirmShelfDrop()
                ShelfStateViewModel.shared.load(providers)
            }
        }
        return true
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}

enum IslandTabs {
    static func ordered(_ raw: String) -> [TabModel] {
        var remaining = tabs
        var ordered = [TabModel]()
        for key in raw.split(separator:",") {
            if let i = remaining.firstIndex(where: { $0.view.rawValue == String(key) }) { ordered.append(remaining.remove(at:i)) }
        }
        return ordered + remaining
    }
    static var defaultPage: NotchViews {
        let key = UserDefaults.standard.string(forKey:"island.default") ?? "home"
        return tabs.first { $0.view.rawValue == key }?.view ?? .home
    }
}

struct IslandTabsSettings: View {
    @AppStorage("island.order") private var order = ""
    @AppStorage("island.hidden") private var hidden = ""
    @AppStorage("island.default") private var initial = "home"
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    private var rows: [TabModel] { IslandTabs.ordered(order) }
    private func move(_ offsets: IndexSet, _ to: Int) {
        var sorted = rows
        sorted.move(fromOffsets:offsets,toOffset:to)
        order = sorted.map { $0.view.rawValue }.joined(separator:",")
    }
    var body: some View {
        Form {
            Section("打开方式") {
                Toggle("记住上次使用的页面",isOn:$coordinator.openLastTabByDefault)
                Toggle("下次展开优先显示最近完成的操作", isOn: $coordinator.smartResultPage)
                Picker("默认页面",selection:$initial) {
                    ForEach(rows) { t in Text(t.label).tag(t.view.rawValue) }
                }.disabled(coordinator.openLastTabByDefault)
                Text("拖入文件和实时动态可直接打开相应页面。隐藏的功能仍可从「更多」使用。").font(.caption).foregroundStyle(.secondary)
            }
            Section("顶部标签 · 拖动排序") {
                ForEach(rows) { t in
                    let key = t.view.rawValue
                    let idx = rows.firstIndex { $0.view == t.view } ?? 0
                    HStack {
                        Label(t.label,systemImage:t.icon)
                        Spacer()
                        Button { move([idx],idx-1) } label: { Image(systemName:"chevron.up") }.disabled(idx==0)
                        Button { move([idx],idx+2) } label: { Image(systemName:"chevron.down") }.disabled(idx==rows.count-1)
                        Toggle("显示",isOn:Binding(get:{ !hidden.split(separator:",").contains(Substring(key)) },set:{ visible in
                            var keys = Set(hidden.split(separator:",").map(String.init))
                            if visible { keys.remove(key) } else { keys.insert(key) }
                            hidden = keys.sorted().joined(separator:",")
                        })).labelsHidden().toggleStyle(.switch)
                    }
                }.onMove(perform:move)
                Button("恢复默认排列") { order = ""; hidden = ""; initial = "home" }
            }
        }.formStyle(.grouped).navigationTitle("顶部功能")
    }
}

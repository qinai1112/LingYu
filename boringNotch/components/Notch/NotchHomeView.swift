//
//  NotchHomeView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-18.
//  Modified by Harsh Vardhan Goswami & Richard Kunkli & Mustafa Ramadan
//

import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers


// MARK: - Main View

struct NotchHomeView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager = WebcamManager.shared
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.homeWidgetDockEnabled) private var homeWidgetDockEnabled
    let albumArtNamespace: Namespace.ID

    var body: some View {
        Group {
            if !coordinator.firstLaunch {
                if homeWidgetDockEnabled {
                    dockContent
                } else {
                    mainContent
                }
            }
        }
        // simplified: use a straightforward opacity transition
        .transition(.opacity)
    }

    private var shouldShowCamera: Bool {
        Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
    }

    private var dockContent: some View {
        HStack(alignment: .center, spacing: 8) {
            HomeWidgetDockView(albumArtNamespace: albumArtNamespace)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if shouldShowCamera {
                CameraPreviewView(webcamManager: webcamManager)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .opacity(vm.notchState == .closed ? 0 : 1)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.76, blendDuration: 0), value: shouldShowCamera)
            }
        }
        .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
    }

    private var mainContent: some View {
        HStack(alignment: .center, spacing: 8) {
            MusicPlayerView(albumArtNamespace: albumArtNamespace)
                .padding(.horizontal, shouldShowCamera ? 3 : 9)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .islandSurface()

            if Defaults[.showCalendar] {
                CalendarView()
                    .frame(width: shouldShowCamera ? 160 : 220)
                    .padding(.horizontal, shouldShowCamera ? 5 : 10)
                    .frame(maxHeight: .infinity)
                    .islandSurface()
                    .onHover { isHovering in
                        vm.isHoveringCalendar = isHovering
                    }
                    .environmentObject(vm)
                    .transition(.opacity)
            }

            if shouldShowCamera {
                CameraPreviewView(webcamManager: webcamManager)
                    .scaledToFit()
                    .opacity(vm.notchState == .closed ? 0 : 1)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.76, blendDuration: 0), value: shouldShowCamera)
            }
        }
        .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
    }
}

struct HomeWidgetDockView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var interaction = NotchInteractionCoordinator.shared
    @Default(.homeWidgetOrder) private var widgetOrder
    @Default(.homeWidgetHidden) private var hiddenWidgets
    @Default(.notchExpandedSize) private var expandedSize
    let albumArtNamespace: Namespace.ID

    private var widthScale: CGFloat {
        switch expandedSize {
        case .standard: return 1.0
        case .large: return 1.12
        case .extraLarge: return 1.24
        }
    }

    private var visibleWidgets: [HomeDockWidgetKind] {
        let hiddenSet = Set(hiddenWidgets)
        var ordered: [HomeDockWidgetKind] = []
        for raw in widgetOrder {
            if let kind = HomeDockWidgetKind(rawValue: raw), !hiddenSet.contains(raw), !ordered.contains(kind) {
                ordered.append(kind)
            }
        }
        for kind in HomeDockWidgetKind.allCases where !hiddenSet.contains(kind.rawValue) && !ordered.contains(kind) {
            ordered.append(kind)
        }
        if ordered.isEmpty {
            return [.player]
        }
        return ordered
    }

    private var hiddenWidgetKinds: [HomeDockWidgetKind] {
        let hiddenSet = Set(hiddenWidgets)
        return HomeDockWidgetKind.allCases.filter { hiddenSet.contains($0.rawValue) }
    }

    private func normalizedOrder() -> [String] {
        var result = widgetOrder.filter { HomeDockWidgetKind(rawValue: $0) != nil }
        for kind in HomeDockWidgetKind.allCases where !result.contains(kind.rawValue) {
            result.append(kind.rawValue)
        }
        return result
    }

    private func moveWidget(_ kind: HomeDockWidgetKind, delta: Int) {
        let visible = visibleWidgets
        guard let idx = visible.firstIndex(of: kind) else { return }
        let targetIdx = idx + delta
        guard visible.indices.contains(targetIdx) else { return }
        let neighbor = visible[targetIdx]

        var order = normalizedOrder()
        guard let i1 = order.firstIndex(of: kind.rawValue),
              let i2 = order.firstIndex(of: neighbor.rawValue) else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            order.swapAt(i1, i2)
            widgetOrder = order
        }
    }

    private func hideWidget(_ kind: HomeDockWidgetKind) {
        guard visibleWidgets.count > 1 else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            if !hiddenWidgets.contains(kind.rawValue) {
                hiddenWidgets.append(kind.rawValue)
            }
        }
    }

    private func restoreWidget(_ kind: HomeDockWidgetKind) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            hiddenWidgets.removeAll { $0 == kind.rawValue }
            var order = normalizedOrder()
            if !order.contains(kind.rawValue) {
                order.append(kind.rawValue)
            }
            widgetOrder = order
        }
    }

    var body: some View {
        let visible = visibleWidgets
        let hidden = hiddenWidgetKinds
        let isEditing = interaction.isHomeEditMode

        GeometryReader { geo in
            let cardHeight = max(112, geo.size.height - 2)
            ScrollView(.horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, kind in
                        ZStack {
                            widgetCard(for: kind)
                                .allowsHitTesting(!isEditing)
                                .scaleEffect(isEditing ? 0.86 : 1.0, anchor: .top)
                                .offset(y: isEditing ? 4 : 0)
                                .opacity(isEditing ? 0.88 : 1.0)

                            if isEditing {
                                HomeWidgetEditOverlay(
                                    title: kind.title,
                                    canMoveLeft: index > 0,
                                    canMoveRight: index < visible.count - 1,
                                    canHide: visible.count > 1,
                                    onMoveLeft: { moveWidget(kind, delta: -1) },
                                    onMoveRight: { moveWidget(kind, delta: 1) },
                                    onHide: { hideWidget(kind) }
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                            }
                        }
                        .frame(width: round(kind.cardWidth * widthScale), height: cardHeight)
                        .clipped()
                    }

                    if isEditing && !hidden.isEmpty {
                        HomeHiddenWidgetsRestoreCard(hidden: hidden) { kind in
                            restoreWidget(kind)
                        }
                        .frame(width: 150, height: cardHeight)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 1)
            }
            .scrollIndicators(.never)
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: isEditing)
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: visible)
        }
    }

    @ViewBuilder
    private func widgetCard(for kind: HomeDockWidgetKind) -> some View {
        switch kind {
        case .player:
            HomePlayerWidgetCard(albumArtNamespace: albumArtNamespace)
        case .lyrics:
            HomeLyricsWidgetCard()
        case .ai:
            HomeAiQuotaWidgetCard()
        case .launcher:
            HomeLauncherWidgetCard()
        case .clock:
            HomeClockWidgetCard()
        case .notes:
            HomeQuickNotesWidgetCard()
        case .pomodoro:
            HomePomodoroWidgetCard()
        case .system:
            HomeSystemPulseWidgetCard()
        case .shortcuts:
            HomeShortcutsWidgetCard()
        }
    }
}

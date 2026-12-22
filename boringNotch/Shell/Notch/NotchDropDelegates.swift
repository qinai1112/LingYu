import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI
import SwiftUIIntrospect
import UniformTypeIdentifiers

@MainActor
extension ContentView {
    func makeUniversalDropDelegate() -> NotchUniversalDropDelegate {
        NotchUniversalDropDelegate(
            isTargeted: $vm.generalDropTargeting,
            currentView: coordinator.currentView,
            onPerformFallbackDrop: { providers in
                vm.dropEvent = true
                if coordinator.currentView == .converter {
                    let preferred = FileConverterManager.shared.preferredModeForDrop()
                    FileConverterManager.shared.clearDragHoverState()
                    return FileConverterManager.shared.handleDroppedProviders(providers, preferredMode: preferred)
                } else if coordinator.currentView == .transfer {
                    return QuickTransferManager.shared.handleDroppedProviders(providers)
                } else {
                    if coordinator.currentView != .shelf {
                        withAnimation(.smooth) {
                            coordinator.currentView = .shelf
                        }
                    }
                    coordinator.confirmShelfDrop()
                    ShelfStateViewModel.shared.load(providers)
                    return true
                }
            }
        )
    }

    @ViewBuilder
    var dragDetector: some View {
        if Defaults[.boringShelf] && vm.notchState == .closed {
            // Keep alpha strictly 0 (Color.clear) on the full 640x210 window when closed:
            // any non-zero alpha (even 0.001) makes macOS WindowServer swallow clicks/hovers
            // across the entire expanded-notch rectangle behind the collapsed pill.
            // Global file drags are detected by DragDetector which opens the solid notch before drop,
            // and NotchLayout itself also handles direct drops on the closed pill.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting, rejectInternalDrag: true) { providers in
                        vm.dropEvent = true
                        if coordinator.currentView == .converter {
                            return FileConverterManager.shared.handleDroppedProviders(providers)
                        } else if coordinator.currentView == .transfer {
                            return QuickTransferManager.shared.handleDroppedProviders(providers)
                        }
                        if coordinator.currentView != .shelf {
                            withAnimation(.smooth) {
                                coordinator.currentView = .shelf
                            }
                        }
                        coordinator.confirmShelfDrop()
                        ShelfStateViewModel.shared.load(providers)
                        return true
                    }
                )
        } else {
            EmptyView()
        }
    }
}

struct FullScreenDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onDrop: () -> Void

    func dropEntered(info _: DropInfo) {
        isTargeted = true
    }

    func dropExited(info _: DropInfo) {
        isTargeted = false
    }

    func performDrop(info _: DropInfo) -> Bool {
        isTargeted = false
        onDrop()
        return true
    }

}

struct NotchUniversalDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let currentView: NotchViews
    let onPerformFallbackDrop: ([NSItemProvider]) -> Bool

    private var acceptsCurrentDrag: Bool {
        guard SharingStateManager.isInternalFileDragActive else { return true }
        guard let source = SharingStateManager.internalFileDragSource else { return false }
        let liveView = SharingStateManager.activeNotchView
        guard source != liveView else { return false }
        return liveView == .transfer || liveView == .converter || liveView == .shelf
    }

    func validateDrop(info: DropInfo) -> Bool {
        // Always return true for valid file/content drags so AppKit never permanently rejects
        // the window before the user drags an internal card onto another top tab pill.
        return info.hasItemsConforming(to: DropInfo.lingyuAcceptedDropTypes)
    }

    func dropEntered(info: DropInfo) {
        let pt = NSEvent.mouseLocation
        Task { @MainActor in
            TabDragSpringRouter.shared.handleDragMoved(to: pt)
        }
        guard acceptsCurrentDrag else {
            isTargeted = false
            return
        }
        isTargeted = true
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let pt = NSEvent.mouseLocation
        Task { @MainActor in
            TabDragSpringRouter.shared.handleDragMoved(to: pt)
        }
        guard acceptsCurrentDrag else {
            isTargeted = false
            // Return nil (not .cancel/.forbidden) so child drop targets like FileShareView or
            // TabSelectionView can still receive drops while still on the source tab.
            return nil
        }
        // Always advertise .copy so macOS never turns the cursor into a forbidden symbol or blocks child drops
        isTargeted = true
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard acceptsCurrentDrag else { return false }
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        if SharingStateManager.isInternalFileDragActive {
            SharingStateManager.internalDropConsumedInternally = true
        }
        return onPerformFallbackDrop(providers)
    }
}

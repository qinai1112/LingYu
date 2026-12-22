import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI

extension AppDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme?.lowercased() == "lingyu" else { return }
        let target = (url.host ?? "").lowercased()
        Task { @MainActor in
            if target == "ai-quota" || target == "ai-billing" {
                Defaults[.aiQuotaEnabled] = true
                AiQuotaManager.shared.activeDeckSubMode = .aiQuota
                AiQuotaManager.shared.deckViewMode = (target == "ai-billing") ? .billing : .rings
                BoringViewCoordinator.shared.currentView = .mediaDeck
                let mouseLocation = NSEvent.mouseLocation
                var viewModel = self.vm
                if Defaults[.showOnAllDisplays] {
                    for screen in NSScreen.screens {
                        if screen.frame.contains(mouseLocation),
                           let uuid = screen.displayUUID,
                           let screenViewModel = self.viewModels[uuid] {
                            viewModel = screenViewModel
                            break
                        }
                    }
                }
                viewModel.open()
                if target == "ai-billing" {
                    await AiQuotaManager.shared.refreshBilling(forceRescan: false)
                } else {
                    await AiQuotaManager.shared.refreshNow(force: false)
                }
            }
        }
    }
}

import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI

extension AppDelegate {
    // Control Center can temporarily hide an item. Its visibility notification
    // must never write back into the user's preference.
    func updateMenuBar(_ enabled: Bool) {
        guard enabled else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }
        guard statusItem == nil else {
            statusItem?.isVisible = true
            return
        }
        // Clear legacy SwiftUI MenuBarExtra (`Item-0`) hidden flags before creating NSStatusItem,
        // otherwise macOS 26 Control Center immediately parks the new item off-screen (`x = -1`).
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "NSStatusItem Visible Item-0")
        defaults.removeObject(forKey: "NSStatusItem VisibleCC Item-0")
        defaults.removeObject(forKey: "NSStatusItem Preferred Position Item-0")
        defaults.set(true, forKey: "NSStatusItem Visible LingYuMenu")
        defaults.set(true, forKey: "NSStatusItem VisibleCC LingYuMenu")

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "LingYuMenu"
        let icon = NSImage(named: "LingYuMenu") ?? NSImage(systemSymbolName: "sparkle", accessibilityDescription: "灵屿")
        icon?.isTemplate = true
        icon?.size = NSSize(width: 18, height: 18)
        item.button?.image = icon
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "灵屿"
        item.button?.setAccessibilityLabel("灵屿")
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, key: String = "") {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        add("AI 用量统计", #selector(showUsage))
        add("下载中心", #selector(showDownloads))
        add("文件操作链", #selector(showChains))
        menu.addItem(.separator())
        add("偏好设置…", #selector(showPreferences), key: ",")
        add("点选窗口居中", #selector(centerWindow))
        add("性能与诊断", #selector(showPerformance))
        add("检查更新…", #selector(checkUpdates))
        menu.addItem(.separator())
        add("重启灵屿", #selector(restartLingYu))
        add("退出灵屿", #selector(quitAction), key: "q")
        item.menu = menu
        statusItem = item
        item.isVisible = true
    }

    @objc func showUsage() { AiUsageStatisticsWindowController.shared.showWindow() }
    @objc func showDownloads() { FileWorkspace.show() }
    @objc func showChains() {
        FileWorkspace.show()
        FileChains.shared.tab = 1
    }
    @objc func showPreferences() { SettingsWindowController.shared.showWindow() }
    @objc func centerWindow() { DispatchQueue.main.async { WindowCenterManager.shared.startWindowSelection() } }
    @objc func showPerformance() { SettingsWindowController.shared.showWindow(tab: "Performance") }
    @objc func checkUpdates() {
        guard !LingYuUpdateManager.shared.isChecking else { return }
        Task { await LingYuUpdateManager.shared.checkForUpdates(interactive: true) }
    }
    @objc func restartLingYu() { ApplicationRelauncher.restart() }

    @objc func togglePopover(_ sender: Any?) {
        if window?.isVisible == true {
            window?.orderOut(nil)
        } else {
            window?.orderFrontRegardless()
        }
    }

    @objc func showMenu() {
        statusItem?.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc func quitAction() {
        NSApplication.shared.terminate(self)
    }
}

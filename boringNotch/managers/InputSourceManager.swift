//
//  InputSourceManager.swift
//  boringNotch
//
//  Smart per-App & per-Browser-Domain IME Auto-Switcher with TSM CJK retry protection
//  and 0.55s non-intrusive cursor/notch HUD feedback.
//

import AppKit
import Carbon
import Combine
import Defaults
import Foundation
import SwiftUI

struct SystemInputSourceInfo: Identifiable, Hashable {
    let id: String
    let localizedName: String
    let isChinese: Bool
    let isAsciiCapable: Bool
}

struct RunningAppSummary: Identifiable, Hashable {
    var id: String { bundleId }
    let bundleId: String
    let appName: String
}

@MainActor
final class InputSourceManager: ObservableObject {
    static let shared = InputSourceManager()

    @Published private(set) var availableSources: [SystemInputSourceInfo] = []
    @Published private(set) var currentLanguage: InputTargetLanguage = .english
    @Published private(set) var currentSourceName: String = ""
    @Published private(set) var closedNotchBadge: InputTargetLanguage? = nil
    @Published private(set) var lastMatchedContext: String = ""

    private var isStarted = false
    private var isScreenLocked = false
    private var workspaceObserver: NSObjectProtocol?
    private var tisNotificationObserver: NSObjectProtocol?
    private var browserPollTask: Task<Void, Never>?
    private var verifySwitchTask: Task<Void, Never>?
    private var notchBadgeTask: Task<Void, Never>?

    private var activeBundleId: String = ""
    private var activeAppPID: pid_t = 0
    private var lastBrowserRuleKey: String = ""
    private var lastObservedSourceId: String = ""
    private var lastObservedLanguage: InputTargetLanguage = .english
    private var suppressManualUntil: Date = .distantPast
    private var rememberedByBundleId: [String: InputTargetLanguage] = [:]

    private static let browserBundleIds: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "company.thebrowser.browser", // Arc
        "com.microsoft.edgemac",
        "com.brave.browser",
        "com.vivaldi.vivaldi",
        "org.mozilla.firefox",
        "com.operasoftware.opera",
        "company.thebrowser.dia"
    ]

    private init() {
        refreshAvailableSources()
        syncCurrentSourceSnapshot()
    }

    // MARK: - Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true
        refreshAvailableSources()
        syncCurrentSourceSnapshot()

        if let front = NSWorkspace.shared.frontmostApplication {
            activeBundleId = front.bundleIdentifier ?? ""
            activeAppPID = front.processIdentifier
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in
                self?.handleApplicationActivated(app)
            }
        }

        let tisChangeName = NSNotification.Name(rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String)
        tisNotificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: tisChangeName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSystemInputSourceChanged()
            }
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
        if let obs = tisNotificationObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            tisNotificationObserver = nil
        }
        browserPollTask?.cancel()
        browserPollTask = nil
        verifySwitchTask?.cancel()
        verifySwitchTask = nil
        notchBadgeTask?.cancel()
        notchBadgeTask = nil
        InputSourceHudController.shared.hideImmediately()
    }

    func setScreenLocked(_ locked: Bool) {
        isScreenLocked = locked
        if locked {
            browserPollTask?.cancel()
            browserPollTask = nil
            InputSourceHudController.shared.hideImmediately()
            closedNotchBadge = nil
        }
    }

    // MARK: - Public Controls & Helpers

    func refreshAvailableSources() {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
            kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any
        ]
        guard let listRef = TISCreateInputSourceList(filter as CFDictionary, false),
              let rawSources = listRef.takeRetainedValue() as? [TISInputSource] else {
            return
        }

        var result: [SystemInputSourceInfo] = []
        var seenIds = Set<String>()
        for src in rawSources {
            guard let sourceId = Self.tisStringProperty(src, key: kTISPropertyInputSourceID),
                  !sourceId.isEmpty,
                  !seenIds.contains(sourceId) else { continue }
            seenIds.insert(sourceId)

            let name = Self.tisStringProperty(src, key: kTISPropertyLocalizedName) ?? sourceId
            let langs = Self.tisLanguagesProperty(src)
            let isAscii = Self.tisBoolProperty(src, key: kTISPropertyInputSourceIsASCIICapable)
            let isChinese = Self.looksLikeChineseSource(id: sourceId, name: name, languages: langs)
            result.append(SystemInputSourceInfo(
                id: sourceId,
                localizedName: name,
                isChinese: isChinese,
                isAsciiCapable: isAscii
            ))
        }
        availableSources = result.sorted { $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending }
    }

    var chineseSourceOptions: [SystemInputSourceInfo] {
        availableSources.filter { $0.isChinese }
    }

    var englishSourceOptions: [SystemInputSourceInfo] {
        let nonChinese = availableSources.filter { !$0.isChinese }
        return nonChinese.isEmpty ? availableSources : nonChinese
    }

    func runningRegularApps() -> [RunningAppSummary] {
        var seen = Set<String>()
        var list: [RunningAppSummary] = []
        let ownId = Bundle.main.bundleIdentifier?.lowercased() ?? ""
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bid = app.bundleIdentifier, !bid.isEmpty else { continue }
            let lower = bid.lowercased()
            if lower == ownId || seen.contains(lower) { continue }
            seen.insert(lower)
            let name = app.localizedName ?? bid
            list.append(RunningAppSummary(bundleId: bid, appName: name))
        }
        return list.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
    }

    func previewHud(language: InputTargetLanguage) {
        triggerHudFeedback(for: language, bypassFullscreenCheck: true)
    }

    func resetDefaultRules() {
        Defaults[.smartInputAppRules] = InputAppRule.defaultRules
        Defaults[.smartInputDomainRules] = InputDomainRule.defaultRules
    }

    // MARK: - App Activation & Browser Domain Handling

    private func handleApplicationActivated(_ app: NSRunningApplication) {
        browserPollTask?.cancel()
        browserPollTask = nil
        lastBrowserRuleKey = ""

        guard Defaults[.smartInputSourceEnabled] else { return }
        guard !shouldSuppressForEnvironment() else { return }

        let newBundleId = app.bundleIdentifier ?? ""
        let ownBundleId = Bundle.main.bundleIdentifier ?? ""
        if newBundleId.isEmpty || newBundleId == ownBundleId { return }

        // Save the language we left the previous app in (when auto-remember is on)
        if Defaults[.smartInputAutoRemember],
           !activeBundleId.isEmpty,
           activeBundleId != ownBundleId,
           findAppRule(bundleId: activeBundleId, appName: "") == nil {
            let leavingLang = readCurrentLanguage()
            rememberedByBundleId[activeBundleId.lowercased()] = leavingLang
        }

        activeBundleId = newBundleId
        activeAppPID = app.processIdentifier
        let appName = app.localizedName ?? newBundleId

        if isApplicationInNativeFullscreen(pid: app.processIdentifier) {
            return
        }

        let lowerBid = newBundleId.lowercased()
        if Defaults[.smartInputEnableBrowserDomains] && Self.browserBundleIds.contains(lowerBid) {
            let pid = app.processIdentifier
            evaluateBrowserDomainAndSwitch(bundleId: newBundleId, appName: appName, pid: pid, isInitialActivation: true)
            startBrowserDomainPolling(bundleId: newBundleId, appName: appName, pid: pid)
            return
        }

        applyAppRuleOrMemory(bundleId: newBundleId, appName: appName)
    }

    private func applyAppRuleOrMemory(bundleId: String, appName: String) {
        if let rule = findAppRule(bundleId: bundleId, appName: appName) {
            lastMatchedContext = "\(appName) → \(rule.target.localizedTitle)"
            switchToLanguage(rule.target, showHudIfChanged: true)
            return
        }

        if Defaults[.smartInputAutoRemember],
           let remembered = rememberedByBundleId[bundleId.lowercased()] {
            lastMatchedContext = "\(appName) (记忆) → \(remembered.localizedTitle)"
            switchToLanguage(remembered, showHudIfChanged: true)
        }
    }

    private func startBrowserDomainPolling(bundleId: String, appName: String, pid: pid_t) {
        browserPollTask?.cancel()
        browserPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          Defaults[.smartInputSourceEnabled],
                          Defaults[.smartInputEnableBrowserDomains],
                          !self.shouldSuppressForEnvironment(),
                          self.activeBundleId == bundleId,
                          self.activeAppPID == pid else {
                        return
                    }
                    self.evaluateBrowserDomainAndSwitch(bundleId: bundleId, appName: appName, pid: pid, isInitialActivation: false)
                }
            }
        }
    }

    private func evaluateBrowserDomainAndSwitch(bundleId: String, appName: String, pid: pid_t, isInitialActivation: Bool) {
        Task { [weak self] in
            let info = await XPCHelperClient.shared.getActiveBrowserDomain(ownerPID: pid)
            await MainActor.run {
                guard let self,
                      self.activeBundleId == bundleId,
                      self.activeAppPID == pid,
                      !self.shouldSuppressForEnvironment() else { return }

                let domain = info?.domain.lowercased() ?? ""
                let title = info?.title.lowercased() ?? ""
                let contextKey = "\(domain)|\(title)"

                if let domainRule = self.findDomainRule(domain: domain, windowTitle: title) {
                    let ruleKey = "domain:\(domainRule.pattern.lowercased()):\(domainRule.target.rawValue)"
                    if isInitialActivation || ruleKey != self.lastBrowserRuleKey {
                        self.lastBrowserRuleKey = ruleKey
                        self.lastMatchedContext = "\(domain.isEmpty ? domainRule.pattern : domain) → \(domainRule.target.localizedTitle)"
                        self.switchToLanguage(domainRule.target, showHudIfChanged: true)
                    }
                    return
                }

                // Only fall back to browser app rule / memory on initial app switch (never fight manual switches inside unmatched tabs)
                if isInitialActivation {
                    self.lastBrowserRuleKey = "none:\(contextKey)"
                    self.applyAppRuleOrMemory(bundleId: bundleId, appName: appName)
                }
            }
        }
    }

    // MARK: - Manual System Switch Observer

    private func handleSystemInputSourceChanged() {
        let prevSourceId = lastObservedSourceId
        let prevLang = lastObservedLanguage
        syncCurrentSourceSnapshot()

        guard lastObservedSourceId != prevSourceId else { return }

        // Remember user's manual override for apps without an explicit rule
        if Date() >= suppressManualUntil {
            if Defaults[.smartInputAutoRemember],
               !activeBundleId.isEmpty,
               activeBundleId != (Bundle.main.bundleIdentifier ?? ""),
               findAppRule(bundleId: activeBundleId, appName: "") == nil {
                rememberedByBundleId[activeBundleId.lowercased()] = currentLanguage
            }

            if Defaults[.smartInputSourceEnabled],
               Defaults[.smartInputShowHudOnManualSwitch],
               !shouldSuppressForEnvironment(),
               !isApplicationInNativeFullscreen(pid: activeAppPID),
               currentLanguage != prevLang {
                triggerHudFeedback(for: currentLanguage, bypassFullscreenCheck: false)
            }
        }
    }

    // MARK: - Carbon TIS Switching with TSM Retry Guard

    private func switchToLanguage(_ target: InputTargetLanguage, showHudIfChanged: Bool) {
        let beforeLang = readCurrentLanguage()
        guard let targetSourceId = resolveSourceId(for: target) else { return }

        let currentId = Self.currentInputSourceID() ?? ""
        if currentId == targetSourceId {
            syncCurrentSourceSnapshot()
            return
        }

        guard let targetSource = findTISInputSource(byId: targetSourceId) else {
            refreshAvailableSources()
            return
        }

        suppressManualUntil = Date().addingTimeInterval(0.45)
        TISSelectInputSource(targetSource)

        verifySwitchTask?.cancel()
        verifySwitchTask = Task { [weak self] in
            // 35ms verification guard against macOS TSM CJK ghost-switch bug
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                let nowId = Self.currentInputSourceID() ?? ""
                if nowId != targetSourceId, let retrySource = self.findTISInputSource(byId: targetSourceId) {
                    self.suppressManualUntil = Date().addingTimeInterval(0.35)
                    TISSelectInputSource(retrySource)
                }
                self.syncCurrentSourceSnapshot()
            }
        }

        currentLanguage = target
        lastObservedLanguage = target
        lastObservedSourceId = targetSourceId

        if showHudIfChanged && beforeLang != target {
            triggerHudFeedback(for: target, bypassFullscreenCheck: false)
        }
    }

    private func triggerHudFeedback(for language: InputTargetLanguage, bypassFullscreenCheck: Bool) {
        let mode = Defaults[.smartInputHudMode]
        guard mode != .off else { return }
        if !bypassFullscreenCheck && shouldSuppressForEnvironment() { return }

        if mode == .notch || mode == .both {
            notchBadgeTask?.cancel()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                closedNotchBadge = language
            }
            notchBadgeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(720))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.2)) {
                        self?.closedNotchBadge = nil
                    }
                }
            }
        }

        if mode == .cursor || mode == .both {
            Task {
                // Fast bounded query for real AX caret rect; smoothly falls back to cursor position if unavailable
                let caretRect = await XPCHelperClient.shared.getFocusedCaretBounds()
                await MainActor.run {
                    InputSourceHudController.shared.show(language: language, caretCGRect: caretRect)
                }
            }
        }
    }

    // MARK: - Matching & Source Resolution

    private func findAppRule(bundleId: String, appName: String) -> InputAppRule? {
        let lowerBid = bundleId.lowercased()
        let lowerName = appName.lowercased()
        let rules = Defaults[.smartInputAppRules]
        if let exact = rules.first(where: { $0.bundleId.lowercased() == lowerBid }) {
            return exact
        }
        if !lowerName.isEmpty {
            return rules.first(where: { $0.appName.lowercased() == lowerName })
        }
        return nil
    }

    private func findDomainRule(domain: String, windowTitle: String) -> InputDomainRule? {
        let rules = Defaults[.smartInputDomainRules]
        for rule in rules {
            let pat = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !pat.isEmpty else { continue }
            if !domain.isEmpty {
                if domain == pat || domain.hasSuffix("." + pat) || domain.contains(pat) {
                    return rule
                }
            }
            if !windowTitle.isEmpty {
                if windowTitle.contains(pat) {
                    return rule
                }
                // Match well-known domain stem against browser title when address bar isn't exposed
                if let stem = Self.domainTitleStem(for: pat), windowTitle.contains(stem) {
                    return rule
                }
            }
        }
        return nil
    }

    private static func domainTitleStem(for pattern: String) -> String? {
        switch pattern {
        case "github.com": return "github"
        case "stackoverflow.com": return "stack overflow"
        case "zhihu.com": return "知乎"
        case "feishu.cn": return "飞书"
        case "bilibili.com": return "哔哩哔哩"
        case "xiaohongshu.com": return "小红书"
        case "docs.qq.com": return "腾讯文档"
        case "wx.qq.com": return "微信"
        default: return nil
        }
    }

    private func resolveSourceId(for target: InputTargetLanguage) -> String? {
        if availableSources.isEmpty {
            refreshAvailableSources()
        }
        switch target {
        case .chinese:
            let pref = Defaults[.smartInputPreferredChineseId]
            if !pref.isEmpty, availableSources.contains(where: { $0.id == pref }) {
                return pref
            }
            return availableSources.first(where: { $0.isChinese })?.id
        case .english:
            let pref = Defaults[.smartInputPreferredEnglishId]
            if !pref.isEmpty, availableSources.contains(where: { $0.id == pref }) {
                return pref
            }
            let preferredOrder = [
                "com.apple.keylayout.ABC",
                "com.apple.keylayout.US",
                "com.apple.keylayout.British"
            ]
            for id in preferredOrder {
                if availableSources.contains(where: { $0.id == id }) {
                    return id
                }
            }
            return availableSources.first(where: { !$0.isChinese && $0.isAsciiCapable })?.id
                ?? availableSources.first(where: { !$0.isChinese })?.id
        }
    }

    private func findTISInputSource(byId sourceId: String) -> TISInputSource? {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceID: sourceId as CFString
        ]
        guard let listRef = TISCreateInputSourceList(filter as CFDictionary, false),
              let sources = listRef.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return sources.first
    }

    private func syncCurrentSourceSnapshot() {
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let sid = Self.tisStringProperty(current, key: kTISPropertyInputSourceID) ?? ""
        let name = Self.tisStringProperty(current, key: kTISPropertyLocalizedName) ?? sid
        let langs = Self.tisLanguagesProperty(current)
        let isZh = Self.looksLikeChineseSource(id: sid, name: name, languages: langs)
        let lang: InputTargetLanguage = isZh ? .chinese : .english
        lastObservedSourceId = sid
        lastObservedLanguage = lang
        currentLanguage = lang
        currentSourceName = name
    }

    private func readCurrentLanguage() -> InputTargetLanguage {
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let sid = Self.tisStringProperty(current, key: kTISPropertyInputSourceID) ?? ""
        let name = Self.tisStringProperty(current, key: kTISPropertyLocalizedName) ?? ""
        let langs = Self.tisLanguagesProperty(current)
        return Self.looksLikeChineseSource(id: sid, name: name, languages: langs) ? .chinese : .english
    }

    private func shouldSuppressForEnvironment() -> Bool {
        if isScreenLocked { return true }
        if KvmManager.shared.isActiveSession { return true }
        return false
    }

    private func isApplicationInNativeFullscreen(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        // Suppress only for exclusive shielding-layer fullscreen windows (games), never normal macOS fullscreen Spaces like Xcode/VS Code.
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let shieldLevel = Int(CGShieldingWindowLevel())
        for info in infoList {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer >= shieldLevel {
                return true
            }
        }
        return false
    }

    // MARK: - Carbon Property Helpers

    private nonisolated static func currentInputSourceID() -> String? {
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        return tisStringProperty(current, key: kTISPropertyInputSourceID)
    }

    private nonisolated static func tisStringProperty(_ source: TISInputSource, key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private nonisolated static func tisBoolProperty(_ source: TISInputSource, key: CFString) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, key) else { return false }
        let cfBool = Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue()
        return CFBooleanGetValue(cfBool)
    }

    private nonisolated static func tisLanguagesProperty(_ source: TISInputSource) -> [String] {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return [] }
        let cfArr = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue()
        return (cfArr as? [String]) ?? []
    }

    private nonisolated static func looksLikeChineseSource(id: String, name: String, languages: [String]) -> Bool {
        let lowerId = id.lowercased()
        let lowerName = name.lowercased()
        if languages.contains(where: { $0.lowercased().hasPrefix("zh") }) {
            return true
        }
        let keywords = ["pinyin", "scim", "tcim", "wubi", "shuangpin", "sogou", "wetype", "rime", "squirrel", "baidu", "zhuyin", "cangjie", "拼音", "五笔", "中文", "双拼", "微信输入法", "搜狗", "鼠须管"]
        return keywords.contains(where: { lowerId.contains($0) || lowerName.contains($0) })
    }
}

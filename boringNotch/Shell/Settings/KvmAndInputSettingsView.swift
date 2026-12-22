import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import LaunchAtLogin
import SwiftUI
import SwiftUIIntrospect

struct KvmSettings: View {
    @ObservedObject var kvm = KvmManager.shared
    @Default(.kvmEnabled) var kvmEnabled
    @Default(.kvmLinkDisplaySwitch) var kvmLinkDisplaySwitch
    @Default(.kvmLocalInputSource) var kvmLocalInputSource
    @Default(.kvmRemoteInputSource) var kvmRemoteInputSource
    @Default(.kvmSyncClipboard) var kvmSyncClipboard
    @Default(.kvmMapCmdToCtrl) var kvmMapCmdToCtrl
    @Default(.kvmInvertScroll) var kvmInvertScroll
    @Default(.kvmPreferredPeerId) var kvmPreferredPeerId
    @Default(.kvmOnlyPairedMode) var kvmOnlyPairedMode
    @Default(.transferOnlyPairedPeers) var transferOnlyPairedPeers

    var body: some View {
        Form {
            Section(header: Text("跨机键鼠共享 (LingYu KVM)"), footer: Text("通过局域网 UDP 实时队列 + AES-256-GCM 加密会话通道，一套键鼠双向控制 Mac 与 Windows。连按 3 次 Esc 随时可强制归还本机控制权。")) {
                Toggle("开启跨机键鼠服务（局域网发现与互控）", isOn: $kvmEnabled)
                    .onChange(of: kvmEnabled) { _, _ in
                        kvm.startIfEnabled()
                    }

                Toggle("宿舍免打扰：仅响应已配对设备（自动静默忽略陌生配对请求）", isOn: $kvmOnlyPairedMode)
                    .onChange(of: kvmOnlyPairedMode) { _, _ in
                        kvm.syncConfigToEngine()
                    }

                Toggle("快传隐私保护：局域网电脑直传仅接收已配对设备（手机扫码仍可用）", isOn: $transferOnlyPairedPeers)
                    .onChange(of: transferOnlyPairedPeers) { _, _ in
                        QuickTransferManager.shared.syncSecurityConfigToServer()
                    }

                Toggle("接管/释放时自动切换显示器信号源（仅点信号源不触发接管）", isOn: $kvmLinkDisplaySwitch)
                    .onChange(of: kvmLinkDisplaySwitch) { _, _ in
                        kvm.syncConfigToEngine()
                    }

                Picker("本机对应的显示器信号源", selection: $kvmLocalInputSource) {
                    ForEach(DisplayInputSource.allCases) { src in
                        Text(src.label).tag(src.rawValue)
                    }
                }
                .onChange(of: kvmLocalInputSource) { _, _ in
                    kvm.syncConfigToEngine()
                }

                Picker("目标电脑对应的显示器信号源", selection: $kvmRemoteInputSource) {
                    ForEach(DisplayInputSource.allCases) { src in
                        Text(src.label).tag(src.rawValue)
                    }
                }
                .onChange(of: kvmRemoteInputSource) { _, _ in
                    kvm.syncConfigToEngine()
                }
            }

            if kvmEnabled {
                Section("连接诊断") {
                    LabeledContent("控制状态",value:kvm.isActiveSession ? kvm.activePeerDisplayName : "待机")
                    if let ms = kvm.roundTrip {
                        LabeledContent("心跳往返延迟",value:"\(ms) ms · " + (ms < 30 ? "流畅" : ms < 100 ? "一般" : "偏高"))
                    }
                    LabeledContent("文本剪贴板",value:!kvmSyncClipboard ? "已关闭" : kvm.lastClipboardSync.map { "上次接收 " + $0.formatted(date:.omitted,time:.standard) } ?? "已开启，尚未接收")
                    LabeledContent("信号源",value:kvm.lastDisplayResult)
                }
            }
            Section(header: Text("跨平台操控习惯")) {
                Toggle("跨机自动同步文本剪贴板", isOn: $kvmSyncClipboard)
                    .onChange(of: kvmSyncClipboard) { _, _ in kvm.syncConfigToEngine() }
                Toggle("跨平台自动映射 Command ↔ Ctrl", isOn: $kvmMapCmdToCtrl)
                    .onChange(of: kvmMapCmdToCtrl) { _, _ in kvm.syncConfigToEngine() }
                Toggle("跨平台自动适配滚轮方向", isOn: $kvmInvertScroll)
                    .onChange(of: kvmInvertScroll) { _, _ in kvm.syncConfigToEngine() }
            }

            Section(header: HStack {
                Text("局域网设备与信任配对")
                Spacer()
                Button("重新扫描") {
                    kvm.refreshPeersNow()
                }
                .controlSize(.small)
            }) {
                if !kvm.isAccessibilityGranted {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text("需要 macOS 辅助功能权限才能拦截与注入键鼠事件")
                            .font(.callout)
                        Spacer()
                        Button("前往授权") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }

                if kvm.discoveredPeers.isEmpty && kvm.trustedPeers.isEmpty {
                    Text("暂未发现其他灵屿设备，请确保对方已启动灵屿 v4.2+ 且处于同一局域网。")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }

                ForEach(kvm.discoveredPeers) { peer in
                    let trusted = kvm.trustedPeers.first(where: { $0.peerId == peer.peerId })
                    HStack {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(peer.deviceName).fontWeight(.medium)
                                Text(peer.platform)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.secondary.opacity(0.18)))
                                if peer.lockScreenCapable {
                                    Text("支持锁屏输入")
                                        .font(.caption2)
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.green.opacity(0.15)))
                                }
                            }
                            Text(peer.ip).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let trusted {
                            if kvm.isActiveSession {
                                Button(kvm.isControllingRemote ? "归还本机" : "释放控制") {
                                    kvm.releaseControlOnly()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button("接管键鼠") {
                                    kvm.startControlling(trustedPeer: trusted, waitForBoot: false, switchDisplayIfLinked: true)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        } else {
                            Button("配对") {
                                kvm.pairWithPeer(peer)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                if !kvm.trustedPeers.isEmpty {
                    ForEach(kvm.trustedPeers) { peer in
                        HStack {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(peer.deviceName)\(peer.peerId == kvmPreferredPeerId ? "（默认联动目标）" : "")")
                                    .font(.callout)
                                Text("上次地址：\(peer.lastIP) · \(kvm.isPeerOnline(peer.peerId) ? "在线" : "离线（切信号源可静默等待开机）")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            TextField("本机备注",text:Binding(get:{ kvm.nicknames[peer.peerId] ?? "" },set:{ kvm.nicknames[peer.peerId] = String($0.prefix(16)) }))
                                .frame(width:86)
                                .help(UserDefaults.standard.object(forKey:"ly.kvm.last."+peer.peerId).map { "上次连接 " + String(describing:$0) } ?? "未记录连接时间")
                            if peer.peerId != kvmPreferredPeerId {
                                Button("设为默认") {
                                    kvmPreferredPeerId = peer.peerId
                                }
                                .controlSize(.small)
                            }
                            Button("取消信任", role: .destructive) {
                                kvm.removeTrustedPeer(peer.peerId)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .navigationTitle("跨机键鼠")
        .onAppear {
            kvm.refreshPeersNow()
        }
    }
}

struct InputSourceSettings: View {
    @ObservedObject private var manager = InputSourceManager.shared

    @Default(.smartInputSourceEnabled) var enabled
    @Default(.smartInputHudMode) var hudMode
    @Default(.smartInputShowHudOnManualSwitch) var showHudOnManualSwitch
    @Default(.smartInputAutoRemember) var autoRemember
    @Default(.smartInputEnableBrowserDomains) var enableBrowserDomains
    @Default(.smartInputPreferredChineseId) var preferredChineseId
    @Default(.smartInputPreferredEnglishId) var preferredEnglishId
    @Default(.smartInputAppRules) var appRules
    @Default(.smartInputDomainRules) var domainRules

    @State private var newDomainPattern: String = ""
    @State private var newDomainTarget: InputTargetLanguage = .english
    @State private var runningApps: [RunningAppSummary] = []

    var body: some View {
        Form {
            Section(header: Text("智能输入法自动切换")) {
                Toggle("启用按应用 / 网站自动切换中英文", isOn: $enabled)

                Picker("切换轻提示样式（0.55s 自动淡出）", selection: $hudMode) {
                    ForEach(InputHudDisplayMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }

                Toggle("手动切换输入法时也显示轻提示", isOn: $showHudOnManualSwitch)
                    .disabled(!enabled || hudMode == .off)

                Toggle("未配规则的应用自动记忆上次离开时的中英文状态", isOn: $autoRemember)
                    .disabled(!enabled)

                Toggle("浏览器按当前网页域名自动切换（Chrome / Safari / Arc / Edge）", isOn: $enableBrowserDomains)
                    .disabled(!enabled)

                HStack(spacing: 8) {
                    Text("当前输入法：\(manager.currentSourceName.isEmpty ? manager.currentLanguage.localizedTitle : manager.currentSourceName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("预览「中」") {
                        manager.previewHud(language: .chinese)
                    }
                    .controlSize(.small)
                    Button("预览「EN」") {
                        manager.previewHud(language: .english)
                    }
                    .controlSize(.small)
                }
            }

            Section(header: HStack {
                Text("中英文目标输入法源")
                Spacer()
                Button("刷新列表") {
                    manager.refreshAvailableSources()
                }
                .controlSize(.small)
            }) {
                Picker("中文输入法", selection: $preferredChineseId) {
                    Text("自动选择已启用的中文输入法").tag("")
                    ForEach(manager.chineseSourceOptions) { src in
                        Text(src.localizedName).tag(src.id)
                    }
                }

                Picker("英文输入法", selection: $preferredEnglishId) {
                    Text("自动选择 ABC / 英文键盘").tag("")
                    ForEach(manager.englishSourceOptions) { src in
                        Text(src.localizedName).tag(src.id)
                    }
                }
            }

            Section(header: HStack {
                Text("应用规则（\(appRules.count) 条）")
                Spacer()
                Menu("添加正在运行的应用") {
                    ForEach(runningApps) { app in
                        Menu(app.appName) {
                            Button("切为英文 (EN)") {
                                addOrUpdateAppRule(bundleId: app.bundleId, appName: app.appName, target: .english)
                            }
                            Button("切为中文 (中)") {
                                addOrUpdateAppRule(bundleId: app.bundleId, appName: app.appName, target: .chinese)
                            }
                        }
                    }
                }
                .controlSize(.small)

                Button("恢复默认") {
                    manager.resetDefaultRules()
                }
                .controlSize(.small)
            }) {
                if appRules.isEmpty {
                    Text("暂无应用规则，可点击右上角「添加正在运行的应用」。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appRules) { rule in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(rule.appName)
                                    .font(.callout)
                                Text(rule.bundleId)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(rule.target.localizedTitle) {
                                toggleAppRuleTarget(bundleId: rule.bundleId)
                            }
                            .buttonStyle(.bordered)
                            .tint(rule.target == .chinese ? .orange : .cyan)
                            .controlSize(.small)

                            Button(role: .destructive) {
                                appRules.removeAll { $0.bundleId.caseInsensitiveCompare(rule.bundleId) == .orderedSame }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section(header: Text("浏览器域名规则（\(domainRules.count) 条）")) {
                HStack(spacing: 8) {
                    TextField("输入域名或关键词，如 github.com / zhihu.com", text: $newDomainPattern)
                        .textFieldStyle(.roundedBorder)
                    Picker("", selection: $newDomainTarget) {
                        Text("EN").tag(InputTargetLanguage.english)
                        Text("中").tag(InputTargetLanguage.chinese)
                    }
                    .labelsHidden()
                    .frame(width: 68)
                    Button("添加") {
                        let cleaned = newDomainPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard !cleaned.isEmpty else { return }
                        addOrUpdateDomainRule(pattern: cleaned, target: newDomainTarget)
                        newDomainPattern = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(newDomainPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                ForEach(domainRules) { rule in
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .foregroundStyle(.secondary)
                        Text(rule.pattern)
                            .font(.callout)
                        Spacer()
                        Button(rule.target.localizedTitle) {
                            toggleDomainRuleTarget(pattern: rule.pattern)
                        }
                        .buttonStyle(.bordered)
                        .tint(rule.target == .chinese ? .orange : .cyan)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            domainRules.removeAll { $0.pattern.caseInsensitiveCompare(rule.pattern) == .orderedSame }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
            }
        }
        .navigationTitle("输入法")
        .onAppear {
            manager.refreshAvailableSources()
            runningApps = manager.runningRegularApps()
        }
    }

    private func addOrUpdateAppRule(bundleId: String, appName: String, target: InputTargetLanguage) {
        var list = appRules
        if let idx = list.firstIndex(where: { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }) {
            list[idx].appName = appName
            list[idx].target = target
        } else {
            list.insert(InputAppRule(bundleId: bundleId, appName: appName, target: target), at: 0)
        }
        appRules = list
    }

    private func toggleAppRuleTarget(bundleId: String) {
        var list = appRules
        if let idx = list.firstIndex(where: { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }) {
            list[idx].target = (list[idx].target == .english) ? .chinese : .english
            appRules = list
        }
    }

    private func addOrUpdateDomainRule(pattern: String, target: InputTargetLanguage) {
        var list = domainRules
        if let idx = list.firstIndex(where: { $0.pattern.caseInsensitiveCompare(pattern) == .orderedSame }) {
            list[idx].target = target
        } else {
            list.insert(InputDomainRule(pattern: pattern, target: target), at: 0)
        }
        domainRules = list
    }

    private func toggleDomainRuleTarget(pattern: String) {
        var list = domainRules
        if let idx = list.firstIndex(where: { $0.pattern.caseInsensitiveCompare(pattern) == .orderedSame }) {
            list[idx].target = (list[idx].target == .english) ? .chinese : .english
            domainRules = list
        }
    }
}

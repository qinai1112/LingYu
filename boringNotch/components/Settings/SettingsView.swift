//
//  SettingsView.swift
//  boringNotch
//
//  Created by Richard Kunkli on 07/08/2024.
//

import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import LaunchAtLogin
import SwiftUI
import SwiftUIIntrospect

struct SettingsView: View {
    @State private var selectedTab = "General"
    @State private var accentColor: Color = .effectiveAccent

    @State private var search = ""
    private struct Page: Identifiable {
        let id, title, icon, keywords: String
        init(_ id:String,_ title:String,_ icon:String,_ keywords:String) {
            self.id=id; self.title=title; self.icon=icon; self.keywords=keywords
        }
    }
    private struct PageGroup { let title:String; let pages:[Page] }
    private let groups = [
        PageGroup(title:"灵动岛",pages:[
            Page("General","通用","gear","悬停 展开 自动 启动 菜单栏 屏幕 显示器"),
            Page("Appearance","外观与交互","eye","颜色 圆角 动画 阴影 透明"),
            Page("Tabs","顶部功能","rectangle.3.group","排序 标签 隐藏 默认 页面 排列"),
            Page("HUD","系统 HUD","dial.medium.fill","音量 亮度 电量"),
            Page("Shortcuts","快捷键","keyboard","热键 按键 截屏 录屏 便签")]),
        PageGroup(title:"媒体与文件",pages:[
            Page("Media","音乐与媒体","play.laptopcomputer","播放器 歌词 频谱 封面 进度条"),
            Page("Screenshots","截录与素材库","camera.viewfinder","截图 截屏 录屏 录制 视频 清空 收藏 对比 画质 最近删除"),
            Page("Shelf","暂存架","books.vertical","文件 拖放 下载"),
            Page("Clipboard","剪贴板","doc.on.clipboard","复制 历史 隐私 粘贴")]),
        PageGroup(title:"工具与设备",pages:[
            Page("KVM","跨机键鼠","rectangle.on.rectangle","快传 同步 延迟 信号源 连接 配对 显示器"),
            Page("Translation","翻译","globe","语言 划词"),
            Page("Calendar","日历","calendar","提醒 日程"),
            Page("InputSource","输入法","character.bubble","键盘 切换")]),
        PageGroup(title:"AI 与系统",pages:[
            Page("AiQuota","AI 额度","gauge.with.dots.needle.67percent","Token 余额 HUD 预警 Codex"),
            Page("LiveActivity","实时动态","bolt.horizontal.circle","Agent 编程助手 GitHub CI 下载"),
            Page("Performance","性能与诊断","waveform.path.ecg","CPU 内存 缓存 报告 采样"),
            Page("Advanced","高级","gearshape.2","更新 权限 隐藏 录屏"),
            Page("About","关于","info.circle","版本")])
    ]
    init() {}

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedTab) {
                ForEach(groups, id: \.title) { group in
                    let results = group.pages.filter { page in
                        search.isEmpty || (page.title + page.id + page.keywords).localizedCaseInsensitiveContains(search)
                    }
                    if !results.isEmpty {
                        Section(group.title) {
                            ForEach(results) { page in
                                NavigationLink(value:page.id) { Label(page.title,systemImage:page.icon) }
                            }
                        }
                    }
                }
            }
            .searchable(text:$search,placement:.sidebar,prompt:"搜索设置")
            .listStyle(SidebarListStyle())
            .tint(.effectiveAccent)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(200)
        } detail: {
            Group {
                switch selectedTab {
                case "Tabs": IslandTabsSettings()
                case "General":
                    GeneralSettings()
                case "Appearance":
                    Appearance()
                case "Media":
                    Media()
                case "Calendar":
                    CalendarSettings()
                case "HUD":
                    HUD()
                case "Shelf":
                    Shelf()
                case "Screenshots":
                    ScreenshotsSettings()
                case "Translation":
                    TranslationSettings()
                case "Clipboard":
                    ClipboardSettings()
                case "KVM":
                    KvmSettings()
                case "InputSource":
                    InputSourceSettings()
                case "AiQuota":
                    AiQuotaSettingsView()
                case "LiveActivity":
                    LiveActivitySettingsView()
                case "Performance":
                    PerformancePanel()
                case "Shortcuts":
                    Shortcuts()
                case "Extensions":
                    GeneralSettings()
                case "Advanced":
                    Advanced()
                case "About":
                    About()
                default:
                    GeneralSettings()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(groups.lazy.flatMap { $0.pages }.first { $0.id == selectedTab }?.title ?? "灵屿设置")
                    .font(.headline)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 700, idealWidth: 800, maxWidth: .infinity, minHeight: 490)
        .background(Color(NSColor.windowBackgroundColor))
        .tint(accentColor)
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("AccentColorChanged"))) { _ in
            accentColor = .effectiveAccent
        }
        .onAppear {
            if let tab = SettingsWindowController.shared.pendingSelectedTab {
                selectedTab = tab
                SettingsWindowController.shared.pendingSelectedTab = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectSettingsTab)) { notification in
            if let tab = notification.object as? String {
                selectedTab = tab
                SettingsWindowController.shared.pendingSelectedTab = nil
            }
        }
    }
}

struct GeneralSettings: View {
    @State private var screens: [(uuid: String, name: String)] = NSScreen.screens.compactMap { screen in
        guard let uuid = screen.displayUUID else { return nil }
        return (uuid, screen.localizedName)
    }
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared

    @Default(.mirrorShape) var mirrorShape
    @Default(.showEmojis) var showEmojis
    @Default(.gestureSensitivity) var gestureSensitivity
    @Default(.minimumHoverDuration) var minimumHoverDuration
    @Default(.nonNotchHeight) var nonNotchHeight
    @Default(.nonNotchHeightMode) var nonNotchHeightMode
    @Default(.notchHeight) var notchHeight
    @Default(.notchHeightMode) var notchHeightMode
    @Default(.showOnAllDisplays) var showOnAllDisplays
    @Default(.multiDisplayMode) var multiDisplayMode
    @Default(.automaticallySwitchDisplay) var automaticallySwitchDisplay
    @Default(.enableGestures) var enableGestures
    @Default(.openNotchOnHover) var openNotchOnHover
    

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { Defaults[.menubarIcon] },
                    set: { Defaults[.menubarIcon] = $0 }
                )) {
                    Text("Show menu bar icon")
                }
                .tint(.effectiveAccent)
                LaunchAtLogin.Toggle("开机自动启动")

                Picker("多屏显示模式", selection: $multiDisplayMode) {
                    ForEach(MultiDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: multiDisplayMode) { _, newMode in
                    let shouldAll = (newMode == .allDisplays)
                    if showOnAllDisplays != shouldAll {
                        showOnAllDisplays = shouldAll
                        NotificationCenter.default.post(
                            name: Notification.Name.showOnAllDisplaysChanged, object: nil)
                    } else {
                        NotificationCenter.default.post(
                            name: Notification.Name.multiDisplayModeChanged, object: nil)
                    }
                }

                if multiDisplayMode == .preferred {
                    Picker("指定显示器", selection: $coordinator.preferredScreenUUID) {
                        ForEach(screens, id: \.uuid) { screen in
                            Text(screen.name).tag(screen.uuid as String?)
                        }
                    }
                    .onChange(of: NSScreen.screens) {
                        screens = NSScreen.screens.compactMap { screen in
                            guard let uuid = screen.displayUUID else { return nil }
                            return (uuid, screen.localizedName)
                        }
                    }
                }

                if multiDisplayMode == .followCursor {
                    Text("鼠标移入其他显示器停留 250ms 后自动迁移（仅收起态且非拖拽/录屏/跨机控制时触发）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("System features")
            }

            Section {
                Picker(
                    selection: $notchHeightMode,
                    label:
                        Text("Notch height on notch displays")
                ) {
                    Text("Match real notch height")
                        .tag(WindowHeightMode.matchRealNotchSize)
                    Text("Match menu bar height")
                        .tag(WindowHeightMode.matchMenuBar)
                    Text("Custom height")
                        .tag(WindowHeightMode.custom)
                }
                .onChange(of: notchHeightMode) {
                    switch notchHeightMode {
                    case .matchRealNotchSize:
                        notchHeight = 38
                    case .matchMenuBar:
                        notchHeight = 44
                    case .custom:
                        notchHeight = 38
                    }
                    NotificationCenter.default.post(
                        name: Notification.Name.notchHeightChanged, object: nil)
                }
                if notchHeightMode == .custom {
                    Slider(value: $notchHeight, in: 15...45, step: 1) {
                        Text("Custom notch size - \(notchHeight, specifier: "%.0f")")
                    }
                    .onChange(of: notchHeight) {
                        NotificationCenter.default.post(
                            name: Notification.Name.notchHeightChanged, object: nil)
                    }
                }
                Picker("Notch height on non-notch displays", selection: $nonNotchHeightMode) {
                    Text("Match menubar height")
                        .tag(WindowHeightMode.matchMenuBar)
                    Text("Match real notch height")
                        .tag(WindowHeightMode.matchRealNotchSize)
                    Text("Custom height")
                        .tag(WindowHeightMode.custom)
                }
                .onChange(of: nonNotchHeightMode) {
                    switch nonNotchHeightMode {
                    case .matchMenuBar:
                        nonNotchHeight = 24
                    case .matchRealNotchSize:
                        nonNotchHeight = 32
                    case .custom:
                        nonNotchHeight = 32
                    }
                    NotificationCenter.default.post(
                        name: Notification.Name.notchHeightChanged, object: nil)
                }
                if nonNotchHeightMode == .custom {
                    Slider(value: $nonNotchHeight, in: 0...40, step: 1) {
                        Text("Custom notch size - \(nonNotchHeight, specifier: "%.0f")")
                    }
                    .onChange(of: nonNotchHeight) {
                        NotificationCenter.default.post(
                            name: Notification.Name.notchHeightChanged, object: nil)
                    }
                }
            } header: {
                Text("Notch sizing")
            }

            NotchBehaviour()

            gestureControls()
        }
        .toolbar {
            Button("Quit app") {
                NSApp.terminate(self)
            }
            .controlSize(.extraLarge)
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("General")
        .onChange(of: openNotchOnHover) {
            if !openNotchOnHover {
                enableGestures = true
            }
        }
    }

    @ViewBuilder
    func gestureControls() -> some View {
        Section {
            Defaults.Toggle(key: .enableGestures) {
                Text("Enable gestures")
            }
                .disabled(!openNotchOnHover)
            if enableGestures {
                Toggle("Change media with horizontal gestures", isOn: .constant(false))
                    .disabled(true)
                Defaults.Toggle(key: .closeGestureEnabled) {
                    Text("Close gesture")
                }
                Slider(value: $gestureSensitivity, in: 100...300, step: 100) {
                    HStack {
                        Text("Gesture sensitivity")
                        Spacer()
                        Text(
                            Defaults[.gestureSensitivity] == 100
                                ? "高" : Defaults[.gestureSensitivity] == 200 ? "中" : "低"
                        )
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            HStack {
                Text("Gesture control")
                customBadge(text: "Beta")
            }
        } footer: {
            Text(
                "Two-finger swipe up on notch to close, two-finger swipe down on notch to open when **Open notch on hover** option is disabled"
            )
            .multilineTextAlignment(.trailing)
            .foregroundStyle(.secondary)
            .font(.caption)
        }
    }

    @ViewBuilder
    func NotchBehaviour() -> some View {
        Section {
            Defaults.Toggle(key: .openNotchOnHover) {
                Text("Open notch on hover")
            }
            Defaults.Toggle(key: .enableHaptics) {
                    Text("Enable haptic feedback")
            }
            Toggle("记住上次使用的页面", isOn: $coordinator.openLastTabByDefault)
            Toggle("下次展开优先显示最近完成的操作", isOn: $coordinator.smartResultPage)
            if openNotchOnHover {
                Slider(value: $minimumHoverDuration, in: 0...1, step: 0.1) {
                    HStack {
                        Text("Hover delay")
                        Spacer()
                        Text("\(minimumHoverDuration, specifier: "%.1f")s")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Notch behavior")
        }
    }
}

struct Charge: View {
    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .showBatteryIndicator) {
                    Text("Show battery indicator")
                }
                Defaults.Toggle(key: .showPowerStatusNotifications) {
                    Text("Show power status notifications")
                }
            } header: {
                Text("General")
            }
            Section {
                Defaults.Toggle(key: .showBatteryPercentage) {
                    Text("Show battery percentage")
                }
                Defaults.Toggle(key: .showPowerStatusIcons) {
                    Text("Show power status icons")
                }
            } header: {
                Text("Battery Information")
            }
        }
        .onAppear {
            Task { @MainActor in
                await XPCHelperClient.shared.isAccessibilityAuthorized()
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Battery")
    }
}

//struct Downloads: View {
//    @Default(.selectedDownloadIndicatorStyle) var selectedDownloadIndicatorStyle
//    @Default(.selectedDownloadIconStyle) var selectedDownloadIconStyle
//    var body: some View {
//        Form {
//            warningBadge("We don't support downloads yet", "It will be supported later on.")
//            Section {
//                Defaults.Toggle(key: .enableDownloadListener) {
//                    Text("Show download progress")
//                }
//                    .disabled(true)
//                Defaults.Toggle(key: .enableSafariDownloads) {
//                    Text("Enable Safari Downloads")
//                }
//                    .disabled(!Defaults[.enableDownloadListener])
//                Picker("Download indicator style", selection: $selectedDownloadIndicatorStyle) {
//                    Text("Progress bar")
//                        .tag(DownloadIndicatorStyle.progress)
//                    Text("Percentage")
//                        .tag(DownloadIndicatorStyle.percentage)
//                }
//                Picker("Download icon style", selection: $selectedDownloadIconStyle) {
//                    Text("Only app icon")
//                        .tag(DownloadIconStyle.onlyAppIcon)
//                    Text("Only download icon")
//                        .tag(DownloadIconStyle.onlyIcon)
//                    Text("Both")
//                        .tag(DownloadIconStyle.iconAndAppIcon)
//                }
//
//            } header: {
//                HStack {
//                    Text("Download indicators")
//                    comingSoonTag()
//                }
//            }
//            Section {
//                List {
//                    ForEach([].indices, id: \.self) { index in
//                        Text("\(index)")
//                    }
//                }
//                .frame(minHeight: 96)
//                .overlay {
//                    if true {
//                        Text("No excluded apps")
//                            .foregroundStyle(Color(.secondaryLabelColor))
//                    }
//                }
//                .actionBar(padding: 0) {
//                    Group {
//                        Button {
//                        } label: {
//                            Image(systemName: "plus")
//                                .frame(width: 25, height: 16, alignment: .center)
//                                .contentShape(Rectangle())
//                                .foregroundStyle(.secondary)
//                        }
//
//                        Divider()
//                        Button {
//                        } label: {
//                            Image(systemName: "minus")
//                                .frame(width: 20, height: 16, alignment: .center)
//                                .contentShape(Rectangle())
//                                .foregroundStyle(.secondary)
//                        }
//                    }
//                }
//            } header: {
//                HStack(spacing: 4) {
//                    Text("Exclude apps")
//                    comingSoonTag()
//                }
//            }
//        }
//        .navigationTitle("Downloads")
//    }
//}

struct HUD: View {
    @EnvironmentObject var vm: BoringViewModel
    @Default(.inlineHUD) var inlineHUD
    @Default(.enableGradient) var enableGradient
    @Default(.optionKeyAction) var optionKeyAction
    @Default(.hudReplacement) var hudReplacement
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @State private var accessibilityAuthorized = false
    
    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Replace system HUD")
                            .font(.headline)
                        Text("Replaces the standard macOS volume, display brightness, and keyboard brightness HUDs with a custom design.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 40)
                    Defaults.Toggle("", key: .hudReplacement)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.large)
                    .disabled(!accessibilityAuthorized)
                }
                
                if !accessibilityAuthorized {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Accessibility access is required to replace the system HUD.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            Button("Request Accessibility") {
                                XPCHelperClient.shared.requestAccessibilityAuthorization()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(.top, 6)
                }
            }
            
            Section {
                Picker("Option key behaviour", selection: $optionKeyAction) {
                    ForEach(OptionKeyAction.allCases) { opt in
                        Text(opt.localizedTitle).tag(opt)
                    }
                }
                
                Picker("Progress bar style", selection: $enableGradient) {
                    Text("Hierarchical")
                        .tag(false)
                    Text("Gradient")
                        .tag(true)
                }
                Defaults.Toggle(key: .systemEventIndicatorShadow) {
                    Text("Enable glowing effect")
                }
                Defaults.Toggle(key: .systemEventIndicatorUseAccent) {
                    Text("Tint progress bar with accent color")
                }
            } header: {
                Text("General")
            }
            .disabled(!hudReplacement)
            
            Section {
                Defaults.Toggle(key: .showOpenNotchHUD) {
                    Text("Show HUD in open notch")
                }
                Defaults.Toggle(key: .showOpenNotchHUDPercentage) {
                    Text("Show percentage")
                }
                .disabled(!Defaults[.showOpenNotchHUD])
            } header: {
                HStack {
                    Text("Open Notch")
                    customBadge(text: "Beta")
                }
            }
            .disabled(!hudReplacement)
            
            Section {
                Picker("HUD style", selection: $inlineHUD) {
                    Text("Default")
                        .tag(false)
                    Text("Inline")
                        .tag(true)
                }
                .onChange(of: Defaults[.inlineHUD]) {
                    if Defaults[.inlineHUD] {
                        withAnimation {
                            Defaults[.systemEventIndicatorShadow] = false
                            Defaults[.enableGradient] = false
                        }
                    }
                }
                
                Defaults.Toggle(key: .showClosedNotchHUDPercentage) {
                    Text("Show percentage")
                }
            } header: {
                Text("Closed Notch")
            }
            .disabled(!Defaults[.hudReplacement])
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("HUDs")
        .task {
            accessibilityAuthorized = await XPCHelperClient.shared.isAccessibilityAuthorized()
        }
        .onAppear {
            XPCHelperClient.shared.startMonitoringAccessibilityAuthorization()
        }
        .onDisappear {
            XPCHelperClient.shared.stopMonitoringAccessibilityAuthorization()
        }
        .onReceive(NotificationCenter.default.publisher(for: .accessibilityAuthorizationChanged)) { notification in
            if let granted = notification.userInfo?["granted"] as? Bool {
                accessibilityAuthorized = granted
            }
        }
    }
}

struct Media: View {
    @Default(.waitInterval) var waitInterval
    @Default(.mediaController) var mediaController
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.hideNotchOption) var hideNotchOption
    @Default(.enableSneakPeek) private var enableSneakPeek
    @Default(.sneakPeekStyles) var sneakPeekStyles

    @Default(.enableLyrics) var enableLyrics
    @Default(.showClosedNotchLyrics) var showClosedNotchLyrics
    @Default(.closedLyricsDisplayMode) var closedLyricsDisplayMode
    @Default(.closedNotchLyricsWidth) var closedNotchLyricsWidth
    @Default(.enableAlbumAmbientGlow) var enableAlbumAmbientGlow
    @Default(.enableLyricsMarquee) var enableLyricsMarquee
    @Default(.lyricsTimeOffset) var lyricsTimeOffset
    @Default(.ignoredMediaApps) var ignoredMediaApps
    @Default(.ignoredMediaAppLabels) var ignoredMediaAppLabels
    @ObservedObject private var musicManager = MusicManager.shared

    var body: some View {
        Form {
            Section {
                Picker("Music Source", selection: $mediaController) {
                    ForEach(availableMediaControllers) { controller in
                        Text(controller.localizedTitle).tag(controller)
                    }
                }
                .onChange(of: mediaController) { _, _ in
                    NotificationCenter.default.post(
                        name: Notification.Name.mediaControllerChanged,
                        object: nil
                    )
                }
            } header: {
                Text("Media Source")
            } footer: {
                if MusicManager.shared.isNowPlayingDeprecated {
                    HStack {
                        Text("YouTube Music requires this third-party app to be installed: ")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                        Link(
                            "https://github.com/pear-devs/pear-desktop",
                            destination: URL(string: "https://github.com/pear-devs/pear-desktop")!
                        )
                        .font(.caption)
                        .foregroundColor(.blue)  // Ensures it's visibly a link
                    }
                } else {
                    Text(
                        "'Now Playing' was the only option on previous versions and works with all media apps."
                    )
                    .foregroundStyle(.secondary)
                    .font(.caption)
                }
            }
            
            Section {
                Toggle(
                    "Show music live activity",
                    isOn: $coordinator.musicLiveActivityEnabled.animation()
                )
                Toggle("Show sneak peek on playback changes", isOn: $enableSneakPeek)
                Picker("Sneak Peek Style", selection: $sneakPeekStyles) {
                    ForEach(SneakPeekStyle.allCases) { style in
                        Text(style.localizedTitle).tag(style)
                    }
                }
                HStack {
                    Stepper(value: $waitInterval, in: 0...10, step: 1) {
                        HStack {
                            Text("Media inactivity timeout")
                            Spacer()
                            Text("\(Defaults[.waitInterval], specifier: "%.0f") seconds")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Picker(
                    selection: $hideNotchOption,
                    label:
                        HStack {
                            Text("Full screen behavior")
                            customBadge(text: "Beta")
                        }
                ) {
                    Text("Hide for all apps").tag(HideNotchOption.always)
                    Text("Hide for media app only").tag(
                        HideNotchOption.nowPlayingOnly)
                    Text("Never hide").tag(HideNotchOption.never)
                }
            } header: {
                Text("Media playback live activity")
            }
            
            Section {
                MusicSlotConfigurationView()
            } header: {
                Text("Media controls")
            } footer: {
                Text("Customize which controls appear in the music player. Volume expands when active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Defaults.Toggle(key: .enableAlbumAmbientGlow) {
                    Text("专辑封面动态环境流光（切歌柔和色调过渡）")
                }

                Defaults.Toggle(key: .enableLyrics) {
                    Text("开启同步歌词（支持 Folia / 网易云等播放器）")
                }

                if enableLyrics {
                    Defaults.Toggle(key: .showClosedNotchLyrics) {
                        Text("灵动岛收起（最小化）时显示纯白实时歌词")
                    }

                    if showClosedNotchLyrics {
                        Picker("收起态歌词形态", selection: $closedLyricsDisplayMode) {
                            ForEach(ClosedLyricsDisplayMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        Defaults.Toggle(key: .enableLyricsMarquee) {
                            Text("长歌词平滑跑马灯（柔边渐隐，不再截断为 …）")
                        }

                        if closedLyricsDisplayMode == .merged {
                            Picker("收起态歌词条宽度", selection: $closedNotchLyricsWidth) {
                                Text("紧凑").tag(CGFloat(260))
                                Text("标准（推荐）").tag(CGFloat(340))
                                Text("宽屏").tag(CGFloat(430))
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    HStack {
                        Stepper(value: $lyricsTimeOffset, in: -2.0...2.0, step: 0.1) {
                            HStack {
                                Text("歌词时间轴微调")
                                Spacer()
                                Text(String(format: "%+.1f 秒", lyricsTimeOffset))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if abs(lyricsTimeOffset) >= 0.05 {
                            Button("归零") {
                                lyricsTimeOffset = 0.0
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                Text("实时同步歌词")
            } footer: {
                Text("自动通过 LRCLIB + 网易云 + 酷狗三源按歌曲时长匹配原版时间轴歌词（外文歌仅显示原文）。遇到个别歌曲歌词略快或略慢，可用时间微调快速校准。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if ignoredMediaApps.isEmpty {
                    Text("当前没有忽略的媒体应用。你也可以直接在灵动岛封面或多源图标上右键「忽略此应用」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(ignoredMediaApps, id: \.self) { appKey in
                        HStack(spacing: 8) {
                            AppIcon(for: appKey)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 18, height: 18)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ignoredMediaAppLabels[appKey] ?? appKey)
                                    .font(.system(size: 12.5, weight: .medium))
                                if let label = ignoredMediaAppLabels[appKey], label.lowercased() != appKey.lowercased() {
                                    Text(appKey)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("恢复") {
                                MusicManager.shared.unignoreMediaApp(appKey)
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("清空忽略名单", role: .destructive) {
                            MusicManager.shared.clearIgnoredMediaApps()
                        }
                        .controlSize(.small)
                    }
                }

                let unignoredRecent = musicManager.recentMediaApps.filter { app in
                    !ignoredMediaApps.contains(where: { $0.lowercased() == app.id.lowercased() })
                }
                if !unignoredRecent.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近检测到的媒体应用（点击快速忽略）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(unignoredRecent) { app in
                                    Button {
                                        MusicManager.shared.ignoreMediaApp(bundleIdentifier: app.id, displayName: app.displayName)
                                    } label: {
                                        HStack(spacing: 4) {
                                            AppIcon(for: app.id)
                                                .resizable()
                                                .aspectRatio(contentMode: .fit)
                                                .frame(width: 13, height: 13)
                                                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                                            Text(app.displayName)
                                                .font(.system(size: 11, weight: .medium))
                                            Image(systemName: "eye.slash")
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            } header: {
                Text("媒体应用忽略名单")
            } footer: {
                Text("多源媒体默认优先显示专业音乐 App；被加入忽略名单的应用（如短视频、会议软件或浏览器广告音频）将不再占用灵动岛。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Media")
    }

    // Only show controller options that are available on this macOS version
    private var availableMediaControllers: [MediaControllerType] {
        if MusicManager.shared.isNowPlayingDeprecated {
            return MediaControllerType.allCases.filter { $0 != .nowPlaying }
        } else {
            return MediaControllerType.allCases
        }
    }
}

struct CalendarSettings: View {
    @ObservedObject private var calendarManager = CalendarManager.shared
    @Default(.showCalendar) var showCalendar: Bool
    @Default(.hideCompletedReminders) var hideCompletedReminders
    @Default(.hideAllDayEvents) var hideAllDayEvents
    @Default(.autoScrollToNextEvent) var autoScrollToNextEvent

    var body: some View {
        Form {
            Defaults.Toggle(key: .showCalendar) {
                Text("Show calendar")
            }
            Defaults.Toggle(key: .hideCompletedReminders) {
                Text("Hide completed reminders")
            }
            Defaults.Toggle(key: .hideAllDayEvents) {
                Text("Hide all-day events")
            }
            Defaults.Toggle(key: .autoScrollToNextEvent) {
                Text("Auto-scroll to next event")
            }
            Defaults.Toggle(key: .showFullEventTitles) {
                Text("Always show full event titles")
            }
            Section(header: Text("Calendars")) {
                if calendarManager.calendarAuthorizationStatus != .fullAccess {
                    Text("Calendar access is denied. Please enable it in System Settings.")
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding()
                    Button("Open Calendar Settings") {
                        if let settingsURL = URL(
                            string:
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
                        ) {
                            NSWorkspace.shared.open(settingsURL)
                        }
                    }
                } else {
                    List {
                        ForEach(calendarManager.eventCalendars, id: \.id) { calendar in
                            Toggle(
                                isOn: Binding(
                                    get: { calendarManager.getCalendarSelected(calendar) },
                                    set: { isSelected in
                                        Task {
                                            await calendarManager.setCalendarSelected(
                                                calendar, isSelected: isSelected)
                                        }
                                    }
                                )
                            ) {
                                Text(calendar.title)
                            }
                            .accentColor(lighterColor(from: calendar.color))
                            .disabled(!showCalendar)
                        }
                    }
                }
            }
            Section(header: Text("Reminders")) {
                if calendarManager.reminderAuthorizationStatus != .fullAccess {
                    Text("Reminder access is denied. Please enable it in System Settings.")
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding()
                    Button("Open Reminder Settings") {
                        if let settingsURL = URL(
                            string:
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"
                        ) {
                            NSWorkspace.shared.open(settingsURL)
                        }
                    }
                } else {
                    List {
                        ForEach(calendarManager.reminderLists, id: \.id) { calendar in
                            Toggle(
                                isOn: Binding(
                                    get: { calendarManager.getCalendarSelected(calendar) },
                                    set: { isSelected in
                                        Task {
                                            await calendarManager.setCalendarSelected(
                                                calendar, isSelected: isSelected)
                                        }
                                    }
                                )
                            ) {
                                Text(calendar.title)
                            }
                            .accentColor(lighterColor(from: calendar.color))
                            .disabled(!showCalendar)
                        }
                    }
                }
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Calendar")
        .onAppear {
            Task {
                await calendarManager.checkCalendarAuthorization()
                await calendarManager.checkReminderAuthorization()
            }
        }
    }
}

func lighterColor(from nsColor: NSColor, amount: CGFloat = 0.14) -> Color {
    let srgb = nsColor.usingColorSpace(.sRGB) ?? nsColor
    var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0,0,0,0)
    srgb.getRed(&r, green: &g, blue: &b, alpha: &a)

    func lighten(_ c: CGFloat) -> CGFloat {
        let increased = c + (1.0 - c) * amount
        return min(max(increased, 0), 1)
    }

    let nr = lighten(r)
    let ng = lighten(g)
    let nb = lighten(b)

    return Color(red: Double(nr), green: Double(ng), blue: Double(nb), opacity: Double(a))
}

struct About: View {
    @State private var showBuildNumber: Bool = false
    @Environment(\.openWindow) var openWindow
    var body: some View {
        VStack {
            Form {
                Section {
                    HStack {
                        Text("产品名称")
                        Spacer()
                        Text("灵屿 LingYu")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("当前版本")
                        Spacer()
                        if showBuildNumber {
                            Text("(\(Bundle.main.buildVersionNumber ?? ""))")
                                .foregroundStyle(.secondary)
                        }
                        Text("v\(Bundle.main.releaseVersionNumber ?? "4.2.0")")
                            .foregroundStyle(.secondary)
                    }
                    .onTapGesture {
                        withAnimation {
                            showBuildNumber.toggle()
                        }
                    }
                } header: {
                    Text("版本信息")
                }

                UpdaterSettingsView()

                HStack(spacing: 30) {
                    Spacer(minLength: 0)
                    Button {
                        if let url = URL(string: "https://github.com/qinai1112/LingYu") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        VStack(spacing: 5) {
                            Image("Github")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 18)
                            Text("GitHub")
                        }
                        .contentShape(Rectangle())
                    }
                    Spacer(minLength: 0)
                }
                .buttonStyle(PlainButtonStyle())
            }
            VStack(spacing: 0) {
                Divider()
                Text("灵屿 LingYu · 跨平台灵动岛效率中心（基于 GPL-3.0 开源）")
                    .foregroundStyle(.secondary)
                    .padding(.top, 5)
                    .padding(.bottom, 7)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .toolbar {
            CheckForUpdatesView()
        }
        .navigationTitle("关于灵屿")
    }
}

struct TranslationSettings: View {
    @ObservedObject var manager = TranslationManager.shared
    @Default(.translationEngine) var engine
    @Default(.translationDirection) var direction
    @Default(.translationAIBaseURL) var apiBaseURL
    @Default(.translationAIModel) var apiModel
    @Default(.saveTranslationHistory) var saveHistory
    @State private var apiKey = ""
    @State private var keyError = false
    @State private var savedKey = ""

    private func persistKey() -> Bool {
        if apiKey != savedKey {
            keyError = !AiQuotaManager.shared.saveTranslationKey(apiKey)
            if !keyError { savedKey = apiKey }
        }
        return !keyError
    }
    @State private var accessibilityAuthorized = false
    @State private var isTestingAPI = false
    @State private var apiTestResult: String? = nil
    @State private var apiTestSucceeded = false

    var body: some View {
        Form {
            Section {
                Picker("翻译引擎", selection: $engine) {
                    ForEach(TranslationEngine.allCases) { item in
                        Text(item.localizedTitle).tag(item)
                    }
                }
                Picker("默认翻译方向", selection: $direction) {
                    ForEach(TranslationDirection.allCases) { item in
                        Text(item.localizedTitle).tag(item)
                    }
                }
            } header: {
                Text("基本设置")
            }

            Section {
                HStack {
                    Text("中英离线语言包状态")
                    Spacer()
                    switch manager.applePackStatus {
                    case .installed:
                        Label("已就绪（离线可用）", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .needsDownload:
                        Label("尚未下载", systemImage: "arrow.down.circle")
                            .foregroundStyle(.orange)
                    case .unsupported:
                        Text("当前系统不支持")
                            .foregroundStyle(.secondary)
                    case .unknown:
                        Text("检测中…")
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Button(manager.applePackStatus == .installed ? "重新检查语言包" : "下载中英离线语言包") {
                        if manager.applePackStatus == .installed {
                            Task { await manager.refreshApplePackStatus() }
                        } else {
                            manager.requestApplePackDownloadFromSettings()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.isDownloadingPack || manager.applePackStatus == .unsupported)

                    if manager.isDownloadingPack {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.leading, 6)
                    }
                }
            } header: {
                Text("苹果原生离线翻译")
            } footer: {
                Text("使用 macOS 内置翻译框架，完全免费、纯离线、秒出结果。首次使用点击上方按钮下载官方中英语言包后即可免弹窗直接翻译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(spacing: 8) {
                    Text("快捷预设")
                        .foregroundStyle(.secondary)
                    Spacer()
                    presetButton("DeepSeek", url: "https://api.deepseek.com/v1", model: "deepseek-chat")
                    presetButton("Gemini", url: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-2.5-flash")
                    presetButton("OpenAI", url: "https://api.openai.com/v1", model: "gpt-4o-mini")
                    presetButton("Ollama", url: "http://localhost:11434/v1", model: "qwen2.5:7b")
                }

                TextField("API 地址 (Base URL)", text: $apiBaseURL)
                    .textFieldStyle(.roundedBorder)
                TextField("模型名称 (Model)", text: $apiModel)
                    .textFieldStyle(.roundedBorder)
                SecureField("API Key（本地 Ollama 可留空）", text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                    .onAppear {
                        if let key = AiQuotaManager.shared.translationKey() {
                            apiKey = key
                            savedKey = key
                            keyError = false
                        } else { keyError = true }
                    }
                    .onSubmit { _ = persistKey() }
                    .onDisappear { _ = persistKey() }
                if keyError { Text("无法读写钥匙串，请检查授权后重试").foregroundStyle(.red) }
                HStack {
                    Button("保存密钥") { _ = persistKey() }.disabled(apiKey == savedKey)
                    Button("测试接口连接") {
                        guard persistKey() else { return }
                        isTestingAPI = true
                        apiTestResult = nil
                        Task {
                            let res = await manager.testCustomAIConnection()
                            await MainActor.run {
                                isTestingAPI = false
                                switch res {
                                case .success(let output):
                                    apiTestSucceeded = true
                                    apiTestResult = "连接成功：\(output)"
                                case .failure(let err):
                                    apiTestSucceeded = false
                                    apiTestResult = err.localizedDescription
                                }
                            }
                        }
                    }
                    .disabled(isTestingAPI)

                    if isTestingAPI {
                        ProgressView()
                            .controlSize(.small)
                    } else if let result = apiTestResult {
                        Text(result)
                            .font(.caption)
                            .foregroundStyle(apiTestSucceeded ? .green : .red)
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("自定义 AI 接口")
            } footer: {
                Text("支持任意 OpenAI 兼容格式接口。将上方「翻译引擎」切换为「自定义 AI 接口」即可启用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("保存翻译历史和当前内容", isOn: $saveHistory)
                    .onChange(of: saveHistory) { _, enabled in
                        if !enabled { manager.clearSavedTranslations() }
                    }
                Button("清空历史和当前内容") {
                    manager.clearAll()
                    manager.clearSavedTranslations()
                }
            } footer: {
                Text("关闭保存会清除本机已存的翻译，当前内容仅保留在本次会话。翻译面板的清空历史仅删除列表。")
            }

            Section {
                Defaults.Toggle(key: .keepNotchOpenInTranslation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("停留在翻译页时不自动收起灵动岛")
                        Text("焦点切到其他软件或鼠标移开后保持展开，方便对照查看译文（点右上角 ⌃ 按钮手动收起）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                KeyboardShortcuts.Recorder("划词 / 剪贴板翻译：", name: .translateSelection)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("划词自动取词权限（辅助功能）")
                        Text(accessibilityAuthorized ? "已授权：选中文字按快捷键即可直接翻译" : "未授权：可点右侧授权实现免复制划词，或先 ⌘C 再按快捷键翻译")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if accessibilityAuthorized {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("请求授权") {
                            XPCHelperClient.shared.requestAccessibilityAuthorization()
                        }
                    }
                }
            } header: {
                Text("快捷触发与截图联动")
            } footer: {
                Text("除快捷键外，在「截图」分区悬停任意截图卡片并点击地球图标，也可离线识别图中文字并自动翻译。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("翻译")
        .modifier(AppleTranslationSettingsDownloadModifier())
        .task {
            XPCHelperClient.shared.startMonitoringAccessibilityAuthorization()
            await manager.refreshApplePackStatus()
            accessibilityAuthorized = await XPCHelperClient.shared.isAccessibilityAuthorized()
        }
        .onDisappear {
            XPCHelperClient.shared.stopMonitoringAccessibilityAuthorization()
        }
        .onReceive(NotificationCenter.default.publisher(for: .accessibilityAuthorizationChanged)) { notification in
            if let granted = notification.userInfo?["granted"] as? Bool {
                accessibilityAuthorized = granted
            }
        }
    }

    private func presetButton(_ title: String, url: String, model: String) -> some View {
        Button(title) {
            apiBaseURL = url
            apiModel = model
        }
        .controlSize(.small)
    }
}

struct ClipboardSettings: View {
    @ObservedObject var manager = ClipboardManager.shared
    @Default(.enableClipboardHistory) var enableClipboardHistory
    @Default(.clipboardHistoryMaxCount) var clipboardHistoryMaxCount

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .enableClipboardHistory) {
                    Text("自动记录剪贴板历史")
                }
                Stepper(value: $clipboardHistoryMaxCount, in: 20...100, step: 10) {
                    HStack {
                        Text("最多保留普通历史条数")
                        Spacer()
                        Text("\(clipboardHistoryMaxCount) 条")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("剪贴板记录设置")
            } footer: {
                Text("历史记录保存在本机。关闭记录不会关闭跨机键鼠会话内的文字同步，请在「跨机键鼠」中单独设置。AI 账户读取和编程助手监控也有独立开关。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Text("当前已保存记录")
                    Spacer()
                    let pinnedCount = manager.items.filter(\.isPinned).count
                    Text("\(manager.items.count) 条（含收藏 \(pinnedCount) 条）")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("清空未收藏记录") {
                        manager.clearUnpinned()
                    }
                    .disabled(!manager.items.contains { !$0.isPinned })

                    Spacer()

                    Button("清空全部（含收藏）", role: .destructive) {
                        manager.clearAll()
                    }
                    .disabled(manager.items.isEmpty)
                }
            } header: {
                Text("存储管理")
            }
        }
        .navigationTitle("剪贴板")
    }
}

struct ScreenshotsSettings: View {
    @ObservedObject var manager = ScreenshotManager.shared
    @ObservedObject var recorder = ScreenRecorderManager.shared
    @Default(.enableScreenshotCapture) var enableScreenshotCapture
    @Default(.screenshotShowIngestionAnimation) var screenshotShowIngestionAnimation
    @Default(.screenshotAutoCopy) var screenshotAutoCopy
    @Default(.screenshotRemoveAfterDrag) var screenshotRemoveAfterDrag
    @Default(.screenshotMaxCount) var screenshotMaxCount
    @Default(.recordingFPS) var recordingFPS
    @Default(.recordingResolutionMaxHeight) var recordingResolutionMaxHeight
    @Default(.recordingCaptureSystemAudio) var recordingCaptureSystemAudio
    @Default(.recordingCaptureMicrophone) var recordingCaptureMicrophone
    @Default(.recordingClickHighlight) var recordingClickHighlight
    @Default(.recordingCountdownSeconds) var recordingCountdownSeconds
    @Default(.recordingAutoOpenEditor) var recordingAutoOpenEditor
    @Default(.recordingMaxCount) var recordingMaxCount

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .enableScreenshotCapture) {
                    Text("接管系统截图（类似晾衣绳，不落桌面）")
                }
                Defaults.Toggle(key: .screenshotShowIngestionAnimation) {
                    Text("截完图后播放灵动岛吸入动效")
                }
                Defaults.Toggle(key: .screenshotAutoCopy) {
                    Text("吸入截图时自动复制到剪贴板")
                }
                Defaults.Toggle(key: .screenshotRemoveAfterDrag) {
                    Text("将截图拖出灵动岛后自动移除")
                }
                Stepper(value: $screenshotMaxCount, in: 10...200, step: 10) {
                    HStack {
                        Text("灵屿最多显示截图数量")
                        Spacer()
                        Text("\(screenshotMaxCount) 张")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("截图吸入设置")
            } footer: {
                Text("开启后，使用 ⌘⇧3 / ⌘⇧4 / ⌘⇧5 截图将跳过右下角浮窗与桌面，直接被吸入灵动岛「截录」分区；超出显示上限的旧截图仅在灵屿列表折叠隐藏，绝不删除本地文件，打开文件夹随时可找回。")
            }

            Section {
                KeyboardShortcuts.Recorder("开始 / 停止录屏：", name: .toggleScreenRecording)

                Picker("默认录屏帧率", selection: $recordingFPS) {
                    Text("144 fps（高刷推荐）").tag(144)
                    Text("60 fps（流畅均衡）").tag(60)
                    Text("30 fps（轻量省空间）").tag(30)
                }

                Picker("默认录屏分辨率", selection: $recordingResolutionMaxHeight) {
                    Text("原屏分辨率").tag(0)
                    Text("最高 1080p").tag(1080)
                }

                Picker("开录倒计时", selection: $recordingCountdownSeconds) {
                    Text("无倒计时（立即开录）").tag(0)
                    Text("3 秒倒计时").tag(3)
                }

                Defaults.Toggle(key: .recordingCaptureSystemAudio) {
                    Text("默认内录系统声音（ScreenCaptureKit 原生免驱动）")
                }
                Defaults.Toggle(key: .recordingCaptureMicrophone) {
                    Text("默认同时录制麦克风")
                }
                Defaults.Toggle(key: .recordingClickHighlight) {
                    Text("默认开启鼠标点击高亮波纹")
                }
                Defaults.Toggle(key: .recordingAutoOpenEditor) {
                    Text("停止录屏后自动弹出「演示精剪浮窗」")
                }

                Stepper(value: $recordingMaxCount, in: 5...50, step: 5) {
                    HStack {
                        Text("灵屿最多显示录屏数量")
                        Spacer()
                        Text("\(recordingMaxCount) 条")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("原生录屏设置")
            } footer: {
                Text("默认停止录制后静默收进灵动岛「截录 → 录屏」卡片条；精剪导出文件默认保存在原片同目录且永不覆盖原片。超出显示上限的旧录屏仅在灵屿列表折叠隐藏，绝不删除本地原文件，打开文件夹随时可找回。")
            }

            Section {
                HStack {
                    Button("打开素材库") { MediaCatalog.shared.show() }
                    Text("截图 / 录屏")
                    Spacer()
                    Text("\(manager.items.count) 张 · \(recorder.items.count) 条")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("打开截图目录") {
                        manager.openScreenshotsFolder()
                    }
                    Button("打开录屏目录") {
                        recorder.openRecordingsFolder()
                    }
                    Spacer()
                    Button("清空截图", role: .destructive) {
                        MediaCatalog.shared.confirmClear(false)
                    }
                    .disabled(manager.items.isEmpty)
                    Button("清空录屏", role: .destructive) {
                        MediaCatalog.shared.confirmClear(true)
                    }
                    .disabled(recorder.items.isEmpty)
                }
            } header: {
                Text("存储管理")
            }
        }
        .navigationTitle("截录")
    }
}

struct Shelf: View {
    
    @Default(.shelfTapToOpen) var shelfTapToOpen: Bool
    @Default(.quickShareProvider) var quickShareProvider
    @Default(.expandedDragDetection) var expandedDragDetection: Bool
    @StateObject private var quickShareService = QuickShareService.shared

    private var selectedProvider: QuickShareProvider? {
        quickShareService.availableProviders.first(where: { $0.id == quickShareProvider })
    }
    
    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .boringShelf) {
                    Text("Enable shelf")
                }
                Defaults.Toggle(key: .openShelfByDefault) {
                    Text("Open shelf by default if items are present")
                }
                Defaults.Toggle(key: .expandedDragDetection) {
                    Text("Expanded drag detection area")
                }
                .onChange(of: expandedDragDetection) {
                    NotificationCenter.default.post(
                        name: Notification.Name.expandedDragDetectionChanged,
                        object: nil
                    )
                }
                Defaults.Toggle(key: .copyOnDrag) {
                    Text("Copy items on drag")
                }
                Defaults.Toggle(key: .autoRemoveShelfItems) {
                    Text("Remove from shelf after dragging")
                }

            } header: {
                HStack {
                    Text("General")
                }
            }
            
            Section {
                Picker("Quick Share Service", selection: $quickShareProvider) {
                    ForEach(quickShareService.availableProviders, id: \.id) { provider in
                        HStack {
                            Group {
                                if let imgData = provider.imageData, let nsImg = NSImage(data: imgData) {
                                    Image(nsImage: nsImg)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                } else {
                                    Image(systemName: "square.and.arrow.up")
                                }
                            }
                            .frame(width: 16, height: 16)
                            .foregroundColor(.accentColor)
                            Text(provider.id == "AirDrop" ? "隔空投送" : provider.id)
                        }
                        .tag(provider.id)
                    }
                }
                .pickerStyle(.menu)
                
                if let selectedProvider = selectedProvider {
                    HStack {
                        Group {
                            if let imgData = selectedProvider.imageData, let nsImg = NSImage(data: imgData) {
                                Image(nsImage: nsImg)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .frame(width: 16, height: 16)
                        .foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前选择：\(selectedProvider.id == "AirDrop" ? "隔空投送" : selectedProvider.id)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("Files dropped on the shelf will be shared via this service")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                // Providers are always enabled; user can pick default service above.
                
            } header: {
                HStack {
                    Text("Quick Share")
                }
            } footer: {
                Text("Choose which service to use when sharing files from the shelf. Click the shelf button to select files, or drag files onto it to share immediately.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Shelf")
        .task {
            await QuickShareService.shared.discoverAvailableProviders()
        }
    }
}

//struct Extensions: View {
//    @State private var effectTrigger: Bool = false
//    var body: some View {
//        Form {
//            Section {
//                List {
//                    ForEach(extensionManager.installedExtensions.indices, id: \.self) { index in
//                        let item = extensionManager.installedExtensions[index]
//                        HStack {
//                            AppIcon(for: item.bundleIdentifier)
//                                .resizable()
//                                .frame(width: 24, height: 24)
//                            Text(item.name)
//                            ListItemPopover {
//                                Text("Description")
//                            }
//                            Spacer(minLength: 0)
//                            HStack(spacing: 6) {
//                                Circle()
//                                    .frame(width: 6, height: 6)
//                                    .foregroundColor(
//                                        isExtensionRunning(item.bundleIdentifier)
//                                            ? .green : item.status == .disabled ? .gray : .red
//                                    )
//                                    .conditionalModifier(isExtensionRunning(item.bundleIdentifier))
//                                { view in
//                                    view
//                                        .shadow(color: .green, radius: 3)
//                                }
//                                Text(
//                                    isExtensionRunning(item.bundleIdentifier)
//                                        ? "Running"
//                                        : item.status == .disabled ? "Disabled" : "Stopped"
//                                )
//                                .contentTransition(.numericText())
//                                .foregroundStyle(.secondary)
//                                .font(.footnote)
//                            }
//                            .frame(width: 60, alignment: .leading)
//
//                            Menu(
//                                content: {
//                                    Button("Restart") {
//                                        let ws = NSWorkspace.shared
//
//                                        if let ext = ws.runningApplications.first(where: {
//                                            $0.bundleIdentifier == item.bundleIdentifier
//                                        }) {
//                                            ext.terminate()
//                                        }
//
//                                        if let appURL = ws.urlForApplication(
//                                            withBundleIdentifier: item.bundleIdentifier)
//                                        {
//                                            ws.openApplication(
//                                                at: appURL, configuration: .init(),
//                                                completionHandler: nil)
//                                        }
//                                    }
//                                    .keyboardShortcut("R", modifiers: .command)
//                                    Button("Disable") {
//                                        if let ext = NSWorkspace.shared.runningApplications.first(
//                                            where: { $0.bundleIdentifier == item.bundleIdentifier })
//                                        {
//                                            ext.terminate()
//                                        }
//                                        extensionManager.installedExtensions[index].status =
//                                            .disabled
//                                    }
//                                    .keyboardShortcut("D", modifiers: .command)
//                                    Divider()
//                                    Button("Uninstall", role: .destructive) {
//                                        //
//                                    }
//                                },
//                                label: {
//                                    Image(systemName: "ellipsis.circle")
//                                        .foregroundStyle(.secondary)
//                                }
//                            )
//                            .controlSize(.regular)
//                        }
//                        .buttonStyle(PlainButtonStyle())
//                        .padding(.vertical, 5)
//                    }
//                }
//                .frame(minHeight: 120)
//                .actionBar {
//                    Button {
//                    } label: {
//                        HStack(spacing: 3) {
//                            Image(systemName: "plus")
//                            Text("Add manually")
//                        }
//                        .foregroundStyle(.secondary)
//                    }
//                    .disabled(true)
//                    Spacer()
//                    Button {
//                        withAnimation(.linear(duration: 1)) {
//                            effectTrigger.toggle()
//                        } completion: {
//                            effectTrigger.toggle()
//                        }
//                        extensionManager.checkIfExtensionsAreInstalled()
//                    } label: {
//                        HStack(spacing: 3) {
//                            Image(systemName: "arrow.triangle.2.circlepath")
//                                .rotationEffect(effectTrigger ? .degrees(360) : .zero)
//                        }
//                        .foregroundStyle(.secondary)
//                    }
//                }
//                .controlSize(.small)
//                .buttonStyle(PlainButtonStyle())
//                .overlay {
//                    if extensionManager.installedExtensions.isEmpty {
//                        Text("No extension installed")
//                            .foregroundStyle(Color(.secondaryLabelColor))
//                            .padding(.bottom, 22)
//                    }
//                }
//            } header: {
//                HStack(spacing: 0) {
//                    Text("Installed extensions")
//                    if !extensionManager.installedExtensions.isEmpty {
//                        Text(" – \(extensionManager.installedExtensions.count)")
//                            .foregroundStyle(.secondary)
//                    }
//                }
//            }
//        }
//        .accentColor(.effectiveAccent)
//        .navigationTitle("Extensions")
//        // TipsView()
//        // .padding(.horizontal, 19)
//    }
//}

struct Appearance: View {
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.mirrorShape) var mirrorShape
    @Default(.sliderColor) var sliderColor
    @Default(.useMusicVisualizer) var useMusicVisualizer
    @Default(.customVisualizers) var customVisualizers
    @Default(.selectedVisualizer) var selectedVisualizer
    @Default(.notchSurfaceMaterial) var notchSurfaceMaterial
    @Default(.notchExpandedSize) var notchExpandedSize
    @Default(.homeWidgetDockEnabled) var homeWidgetDockEnabled
    @Default(.homePlayerSkin) var homePlayerSkin
    @Default(.homeClockSkin) var homeClockSkin
    @Default(.closedNotchCenterStyle) var closedNotchCenterStyle
    @Default(.closedNotchCenterMicroWidget) var closedCenterMicroWidget
    @Default(.closedNotchLeftMicroWidget) var closedLeftMicroWidget
    @Default(.closedNotchRightMicroWidget) var closedRightMicroWidget
    @Default(.closedNotchRightCapsuleIndependent) var rightCapsuleIndependent
    @Default(.closedNotchRightCapsuleLeftWidget) var rightCapsuleLeftWidget
    @Default(.closedNotchRightCapsuleRightWidget) var rightCapsuleRightWidget
    @Default(.homeLauncherAppPaths) var homeLauncherAppPaths

    let icons: [String] = ["logo2"]
    @State private var selectedIcon: String = "logo2"
    @State private var selectedListVisualizer: CustomVisualizer? = nil
    @State private var isPresented: Bool = false
    @State private var name: String = ""
    @State private var url: String = ""
    @State private var speed: CGFloat = 1.0
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("壳体材质")
                        .font(.callout.weight(.medium))
                    HStack(spacing: 10) {
                        ForEach(NotchSurfaceMaterial.allCases) { item in
                            SettingsVisualOptionCard(
                                title: item.displayName,
                                subtitle: item == .pure ? "纯黑零透" : (item == .smoked ? "沉稳雾面" : "45° 镜面玻璃"),
                                isSelected: notchSurfaceMaterial == item,
                                action: {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                        notchSurfaceMaterial = item
                                    }
                                }
                            ) {
                                ZStack {
                                    LinearGradient(
                                        colors: item == .pure
                                            ? [Color(white: 0.14), Color(white: 0.08)]
                                            : [Color(red: 0.18, green: 0.42, blue: 0.88), Color(red: 0.56, green: 0.34, blue: 0.84)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(
                                            item == .pure
                                                ? Color.black
                                                : (item == .smoked ? Color.black.opacity(0.80) : Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.52))
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(
                                                    IslandStyle.liquidGlassBorder(
                                                        topLeadingOpacity: item == .liquid ? 0.65 : (item == .smoked ? 0.30 : 0.18),
                                                        midOpacity: 0.08,
                                                        bottomTrailingOpacity: item == .liquid ? 0.35 : 0.12
                                                    ),
                                                    lineWidth: 1
                                                )
                                        )
                                        .frame(width: 58, height: 22)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 8) {
                    Text("灵屿展开态尺寸")
                        .font(.callout.weight(.medium))
                    HStack(spacing: 10) {
                        ForEach(NotchExpandedSizePreset.allCases) { preset in
                            let barW: CGFloat = preset == .standard ? 46 : (preset == .large ? 60 : 74)
                            let barH: CGFloat = preset == .standard ? 16 : (preset == .large ? 21 : 26)
                            let dimText = "\(Int(preset.openSize.width)) × \(Int(preset.openSize.height))"
                            SettingsVisualOptionCard(
                                title: preset.displayName,
                                subtitle: dimText,
                                isSelected: notchExpandedSize == preset,
                                action: {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                        notchExpandedSize = preset
                                    }
                                }
                            ) {
                                ZStack(alignment: .top) {
                                    Color.primary.opacity(0.05)
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(
                                            notchExpandedSize == preset
                                                ? Color.accentColor.opacity(0.28)
                                                : Color.primary.opacity(0.16)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(
                                                    notchExpandedSize == preset ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.22),
                                                    lineWidth: 1
                                                )
                                        )
                                        .frame(width: barW, height: barH)
                                        .padding(.top, 7)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                Defaults.Toggle(key: .enableAlbumAmbientGlow) {
                    Text("专辑封面动态环境流光（切歌柔和色调过渡）")
                }

                Picker("收起态中间主岛形态", selection: $closedNotchCenterStyle) {
                    ForEach(ClosedNotchCenterStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Defaults.Toggle(key: .notchMinimalHeaderStyle) {
                    Text("顶栏极简胶囊模式（仅当前选中项展开中文标题，零抖动）")
                }

                Defaults.Toggle(key: .notchShowFloatingLock) {
                    Text("顶栏显示展开锁定按钮（固定展开，按 Esc 随时解锁收起）")
                }

                Picker("空闲主岛微状态 · 左槽", selection: $closedLeftMicroWidget) {
                    ForEach(ClosedNotchMicroWidget.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }

                Picker("空闲主岛微状态 · 右槽", selection: $closedRightMicroWidget) {
                    ForEach(ClosedNotchMicroWidget.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }

                Defaults.Toggle(key: .closedNotchRightCapsuleIndependent) {
                    Text("播歌时右侧弹出胶囊独立配置（关闭则与空闲主岛共用，也可直接右键胶囊切换）")
                }

                if rightCapsuleIndependent {
                    Picker("右侧弹出胶囊 · 左槽", selection: $rightCapsuleLeftWidget) {
                        ForEach(ClosedNotchMicroWidget.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }

                    Picker("右侧弹出胶囊 · 右槽", selection: $rightCapsuleRightWidget) {
                        ForEach(ClosedNotchMicroWidget.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                }

                Defaults.Toggle(key: .homeWidgetDockEnabled) {
                    Text("首页横向组件栏（9 款组件，顶栏圆钮可编辑排序与显隐）")
                }

                if homeWidgetDockEnabled {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("首页播放器外观")
                            .font(.callout.weight(.medium))
                        HStack(spacing: 10) {
                            ForEach(HomePlayerSkin.allCases) { skin in
                                SettingsVisualOptionCard(
                                    title: skin.displayName,
                                    subtitle: skin == .cassette ? "分体透明磁带机" : "封面弥散与居中播控",
                                    isSelected: homePlayerSkin == skin,
                                    action: {
                                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                            homePlayerSkin = skin
                                        }
                                    }
                                ) {
                                    ZStack {
                                        LinearGradient(
                                            colors: skin == .cassette
                                                ? [Color(red: 0.14, green: 0.15, blue: 0.19), Color(red: 0.08, green: 0.09, blue: 0.11)]
                                                : [Color(red: 0.14, green: 0.28, blue: 0.48), Color(red: 0.24, green: 0.14, blue: 0.36)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                        if skin == .cassette {
                                            HStack(spacing: 10) {
                                                Circle().stroke(Color.white.opacity(0.7), lineWidth: 2).frame(width: 14, height: 14)
                                                Circle().stroke(Color.white.opacity(0.7), lineWidth: 2).frame(width: 14, height: 14)
                                                RoundedRectangle(cornerRadius: 4).fill(Color.orange).frame(width: 14, height: 14)
                                            }
                                        } else {
                                            HStack(spacing: 8) {
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .fill(LinearGradient(colors: [.cyan, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                                                    .frame(width: 22, height: 22)
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Capsule().fill(Color.white.opacity(0.85)).frame(width: 34, height: 3.5)
                                                    Capsule().fill(Color.white.opacity(0.45)).frame(width: 24, height: 3)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("首页时钟外观")
                            .font(.callout.weight(.medium))
                        HStack(spacing: 10) {
                            ForEach(HomeClockSkin.allCases) { skin in
                                SettingsVisualOptionCard(
                                    title: skin.displayName,
                                    subtitle: skin == .saturn ? "深邃星空星环" : "清新晴空渐变",
                                    isSelected: homeClockSkin == skin,
                                    action: {
                                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                            homeClockSkin = skin
                                        }
                                    }
                                ) {
                                    ZStack {
                                        LinearGradient(
                                            colors: skin == .saturn
                                                ? [Color(red: 0.05, green: 0.07, blue: 0.14), Color(red: 0.12, green: 0.14, blue: 0.28)]
                                                : [Color(red: 0.24, green: 0.62, blue: 0.96), Color(red: 0.56, green: 0.82, blue: 0.99)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                        Text("09:41")
                                            .font(.system(size: 14, weight: .bold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("快捷启动应用（点击图标替换，最多 6 个）")
                                .font(.callout)
                            Spacer()
                            if !homeLauncherAppPaths.isEmpty {
                                Button("恢复默认") {
                                    homeLauncherAppPaths = []
                                }
                                .controlSize(.small)
                            }
                        }
                        let currentApps = HomeAppLauncherCatalog.resolvedAppPaths(from: homeLauncherAppPaths)
                        HStack(spacing: 10) {
                            ForEach(Array(currentApps.enumerated()), id: \.offset) { idx, path in
                                let name = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
                                Button {
                                    if let newPath = HomeAppLauncherCatalog.pickApplicationPath() {
                                        var updated = currentApps
                                        updated[idx] = newPath
                                        homeLauncherAppPaths = updated
                                    }
                                } label: {
                                    VStack(spacing: 2) {
                                        Image(nsImage: HomeAppLauncherCatalog.cachedIcon(for: path))
                                            .resizable()
                                            .frame(width: 28, height: 28)
                                        Text(name)
                                            .font(.caption2)
                                            .lineLimit(1)
                                            .frame(width: 48)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("点击替换 \(name)")
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("灵屿视效与首页组件")
            }

            Section {
                Toggle("Always show tabs", isOn: $coordinator.alwaysShowTabs)
                Defaults.Toggle(key: .settingsIconInNotch) {
                    Text("Show settings icon in notch")
                }
                Defaults.Toggle(key: .enableShadow) {
                    Text("灵动岛窗口阴影")
                }

            } header: {
                Text("General")
            }

            Section {
                Defaults.Toggle(key: .coloredSpectrogram) {
                    Text("Colored spectrogram")
                }
                Defaults
                    .Toggle("Player tinting", key: .playerColorTinting)
                Defaults.Toggle(key: .lightingEffect) {
                    Text("Enable blur effect behind album art")
                }
                Picker("Slider color", selection: $sliderColor) {
                    ForEach(SliderColorEnum.allCases, id: \.self) { option in
                        Text(option.localizedTitle)
                    }
                }
            } header: {
                Text("Media")
            }

            Section {
                List {
                    ForEach(customVisualizers, id: \.self) { visualizer in
                        HStack {
                            LottieView(
                                url: visualizer.url, speed: visualizer.speed,
                                loopMode: .loop
                            )
                            .frame(width: 30, height: 30, alignment: .center)
                            Text(visualizer.name)
                            Spacer(minLength: 0)
                            if selectedVisualizer == visualizer {
                                Text("selected")
                                    .font(.caption)
                                    .fontWeight(.medium)
                                    .foregroundStyle(.secondary)
                                    .padding(.trailing, 8)
                            }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .padding(.vertical, 2)
                        .background(
                            selectedListVisualizer != nil
                                ? selectedListVisualizer == visualizer
                                    ? Color.effectiveAccent : Color.clear : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selectedListVisualizer == visualizer {
                                selectedListVisualizer = nil
                                return
                            }
                            selectedListVisualizer = visualizer
                        }
                    }
                }
                .safeAreaPadding(
                    EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0)
                )
                .frame(minHeight: 120)
                .actionBar {
                    HStack(spacing: 5) {
                        Button {
                            name = ""
                            url = ""
                            speed = 1.0
                            isPresented.toggle()
                        } label: {
                            Image(systemName: "plus")
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                        }
                        Divider()
                        Button {
                            if let visualizer = selectedListVisualizer {
                                selectedListVisualizer = nil
                                if let idx = customVisualizers.firstIndex(of: visualizer) {
                                    customVisualizers.remove(at: idx)
                                }
                                if visualizer == selectedVisualizer && !customVisualizers.isEmpty {
                                    selectedVisualizer = customVisualizers[0]
                                }
                            }
                        } label: {
                            Image(systemName: "minus")
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                        }
                    }
                }
                .controlSize(.small)
                .buttonStyle(PlainButtonStyle())
                .overlay {
                    if customVisualizers.isEmpty {
                        Text("No custom visualizer")
                            .foregroundStyle(Color(.secondaryLabelColor))
                            .padding(.bottom, 22)
                    }
                }
                .sheet(isPresented: $isPresented) {
                    VStack(alignment: .leading) {
                        Text("Add new visualizer")
                            .font(.largeTitle.bold())
                            .padding(.vertical)
                        TextField("Name", text: $name)
                        TextField("Lottie JSON URL", text: $url)
                        HStack {
                            Text("Speed")
                            Spacer(minLength: 80)
                            Text("\(speed, specifier: "%.1f")s")
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(.secondary)
                            Slider(value: $speed, in: 0...2, step: 0.1)
                        }
                        .padding(.vertical)
                        HStack {
                            Button {
                                isPresented.toggle()
                            } label: {
                                Text("Cancel")
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }

                            Button {
                                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                                let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmedName.isEmpty,
                                      let parsedURL = URL(string: trimmedURL),
                                      let scheme = parsedURL.scheme?.lowercased(),
                                      (scheme == "http" || scheme == "https") else {
                                    return
                                }
                                let visualizer: CustomVisualizer = .init(
                                    UUID: UUID(),
                                    name: trimmedName,
                                    url: parsedURL,
                                    speed: speed
                                )

                                if !customVisualizers.contains(visualizer) {
                                    customVisualizers.append(visualizer)
                                }

                                isPresented.toggle()
                            } label: {
                                Text("Add")
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme == nil)
                            .buttonStyle(BorderedProminentButtonStyle())
                        }
                    }
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .controlSize(.extraLarge)
                    .padding()
                }
            } header: {
                HStack(spacing: 0) {
                    Text("Custom visualizers (Lottie)")
                    if !Defaults[.customVisualizers].isEmpty {
                        Text(" – \(Defaults[.customVisualizers].count)")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Defaults.Toggle(key: .showMirror) {
                    Text("Enable boring mirror")
                }
                    .disabled(!checkVideoInput())
                Picker("Mirror shape", selection: $mirrorShape) {
                    Text("Circle")
                        .tag(MirrorShapeEnum.circle)
                    Text("Square")
                        .tag(MirrorShapeEnum.rectangle)
                }
                Defaults.Toggle(key: .showNotHumanFace) {
                    Text("Show cool face animation while inactive")
                }
            } header: {
                HStack {
                    Text("Additional features")
                }
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Appearance")
    }

    func checkVideoInput() -> Bool {
        if AVCaptureDevice.default(for: .video) != nil {
            return true
        }

        return false
    }
}

struct Advanced: View {
    @Default(.useCustomAccentColor) var useCustomAccentColor
    @Default(.customAccentColorData) var customAccentColorData
    @Default(.extendHoverArea) var extendHoverArea
    @Default(.showOnLockScreen) var showOnLockScreen
    @Default(.hideFromScreenRecording) var hideFromScreenRecording
    
    @State private var customAccentColor: Color = .accentColor
    @State private var selectedPresetColor: PresetAccentColor? = nil
    let icons: [String] = ["logo2"]
    @State private var selectedIcon: String = "logo2"
    
    // macOS accent colors
    enum PresetAccentColor: String, CaseIterable, Identifiable {
        case blue = "Blue"
        case purple = "Purple"
        case pink = "Pink"
        case red = "Red"
        case orange = "Orange"
        case yellow = "Yellow"
        case green = "Green"
        case graphite = "Graphite"
        
        var id: String { self.rawValue }
        
        var color: Color {
            switch self {
            case .blue: return Color(red: 0.0, green: 0.478, blue: 1.0)
            case .purple: return Color(red: 0.686, green: 0.322, blue: 0.871)
            case .pink: return Color(red: 1.0, green: 0.176, blue: 0.333)
            case .red: return Color(red: 1.0, green: 0.271, blue: 0.227)
            case .orange: return Color(red: 1.0, green: 0.584, blue: 0.0)
            case .yellow: return Color(red: 1.0, green: 0.8, blue: 0.0)
            case .green: return Color(red: 0.4, green: 0.824, blue: 0.176)
            case .graphite: return Color(red: 0.557, green: 0.557, blue: 0.576)
            }
        }
    }
    
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    // Toggle between system and custom
                    Picker("Accent color", selection: $useCustomAccentColor) {
                        Text("System").tag(false)
                        Text("Custom").tag(true)
                    }
                    .pickerStyle(.segmented)
                    
                    if !useCustomAccentColor {
                        // System accent info
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                AccentCircleButton(
                                    isSelected: true,
                                    color: .accentColor,
                                    isSystemDefault: true
                                ) {}
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Using System Accent")
                                        .font(.body)
                                    Text("Your macOS system accent color")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    } else {
                        // Custom color options
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Color Presets")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(.secondary)
                            
                            HStack(spacing: 12) {
                                ForEach(PresetAccentColor.allCases) { preset in
                                    AccentCircleButton(
                                        isSelected: selectedPresetColor == preset,
                                        color: preset.color,
                                        isMulticolor: false
                                    ) {
                                        selectedPresetColor = preset
                                        customAccentColor = preset.color
                                        saveCustomColor(preset.color)
                                    }
                                }
                                Spacer()
                            }
                            
                            Divider()
                                .padding(.vertical, 4)
                            
                            // Custom color picker
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Pick a Color")
                                        .font(.body)
                                    Text("Choose any color")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                
                                Spacer()
                                
                                ColorPicker(selection: Binding(
                                    get: { customAccentColor },
                                    set: { newColor in
                                        customAccentColor = newColor
                                        selectedPresetColor = nil
                                        saveCustomColor(newColor)
                                    }
                                ), supportsOpacity: false) {
                                    ZStack {
                                        Circle()
                                            .fill(customAccentColor)
                                            .frame(width: 32, height: 32)
                                        
                                        if selectedPresetColor == nil {
                                            Circle()
                                                .strokeBorder(.primary.opacity(0.3), lineWidth: 2)
                                                .frame(width: 32, height: 32)
                                        }
                                    }
                                }
                                .labelsHidden()
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Accent color")
            } footer: {
                Text("Choose between your system accent color or customize it with your own selection.")
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
            .onAppear {
                initializeAccentColorState()
            }
            
            Section {
                Defaults.Toggle(key: .enableShadow) {
                    Text("灵动岛窗口阴影")
                }
                Defaults.Toggle(key: .cornerRadiusScaling) {
                    Text("Corner radius scaling")
                }
            } header: {
                Text("Window Appearance")
            }
            
            Section {
                Defaults.Toggle(key: .extendHoverArea) {
                    Text("Extend hover area")
                }
                Defaults.Toggle(key: .hideTitleBar) {
                    Text("Hide title bar")
                }
                Defaults.Toggle(key: .showOnLockScreen) {
                    Text("Show notch on lock screen")
                }
                Defaults.Toggle(key: .hideFromScreenRecording) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("录屏时隐藏灵动岛")
                        Text("关闭后，系统录屏与灵屿内置录屏均可录制到灵动岛画面")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Window Behavior")
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Advanced")
        .onAppear {
            loadCustomColor()
        }
    }
    
    private func forceUiUpdate() {
        // Force refresh the UI
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("AccentColorChanged"), object: nil)
        }
    }
    
    private func saveCustomColor(_ color: Color) {
        let nsColor = NSColor(color)
        if let colorData = try? NSKeyedArchiver.archivedData(withRootObject: nsColor, requiringSecureCoding: false) {
            Defaults[.customAccentColorData] = colorData
            forceUiUpdate()
        }
    }
    
    private func loadCustomColor() {
        if let colorData = Defaults[.customAccentColorData],
           let nsColor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: colorData) {
            customAccentColor = Color(nsColor: nsColor)
            
            // Check if loaded color matches a preset
            selectedPresetColor = nil
            for preset in PresetAccentColor.allCases {
                if colorsAreEqual(Color(nsColor: nsColor), preset.color) {
                    selectedPresetColor = preset
                    break
                }
            }
        }
    }
    
    private func colorsAreEqual(_ color1: Color, _ color2: Color) -> Bool {
        let nsColor1 = NSColor(color1).usingColorSpace(.sRGB) ?? NSColor(color1)
        let nsColor2 = NSColor(color2).usingColorSpace(.sRGB) ?? NSColor(color2)
        
        return abs(nsColor1.redComponent - nsColor2.redComponent) < 0.01 &&
               abs(nsColor1.greenComponent - nsColor2.greenComponent) < 0.01 &&
               abs(nsColor1.blueComponent - nsColor2.blueComponent) < 0.01
    }
    
    private func initializeAccentColorState() {
        if !useCustomAccentColor {
            selectedPresetColor = nil // Multicolor is selected when useCustomAccentColor is false
        } else {
            loadCustomColor()
        }
    }
}

// MARK: - Accent Circle Button Component
struct AccentCircleButton: View {
    let isSelected: Bool
    let color: Color
    var isSystemDefault: Bool = false
    var isMulticolor: Bool = false
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            ZStack {
                // Color circle
                Circle()
                    .fill(color)
                    .frame(width: 32, height: 32)
                
                // Subtle border
                Circle()
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    .frame(width: 32, height: 32)
                
                // Apple-style highlight ring around the middle when selected
                if isSelected {
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(0.5),
                            lineWidth: 2
                        )
                        .frame(width: 28, height: 28)
                }
            }
        }
        .buttonStyle(.plain)
        .help(isSystemDefault ? "Use your macOS system accent color" : "")
    }
}

struct Shortcuts: View {
    var body: some View {
        Form {
            Section {
                KeyboardShortcuts.Recorder("Toggle Sneak Peek:", name: .toggleSneakPeek)
            } header: {
                Text("Media")
            } footer: {
                Text(
                    "Sneak Peek shows the media title and artist under the notch for a few seconds."
                )
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.secondary)
                .font(.caption)
            }
            Section {
                KeyboardShortcuts.Recorder("Toggle Notch Open:", name: .toggleNotchOpen)
                KeyboardShortcuts.Recorder("划词 / 剪贴板翻译：", name: .translateSelection)
                KeyboardShortcuts.Recorder("开始 / 停止录屏：", name: .toggleScreenRecording)
                KeyboardShortcuts.Recorder("长截图（滚动拼接）：", name: .scrollingScreenshot)
                KeyboardShortcuts.Recorder("速记便签（一键直达输入）：", name: .quickNote)
                KeyboardShortcuts.Recorder("点选窗口居中：", name: .centerWindowPicker)
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Shortcuts")
    }
}

func proFeatureBadge() -> some View {
    Text("Upgrade to Pro")
        .foregroundStyle(Color(red: 0.545, green: 0.196, blue: 0.98))
        .font(.footnote.bold())
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 4).stroke(
                Color(red: 0.545, green: 0.196, blue: 0.98), lineWidth: 1))
}

func comingSoonTag() -> some View {
    Text("Coming soon")
        .foregroundStyle(.secondary)
        .font(.footnote.bold())
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(Color(nsColor: .secondarySystemFill))
        .clipShape(.capsule)
}

func customBadge(text: String) -> some View {
    let displayText: String = {
        switch text {
        case "Beta": return "测试版"
        case "Coming soon": return "即将推出"
        default: return text
        }
    }()
    return Text(displayText)
        .foregroundStyle(.secondary)
        .font(.footnote.bold())
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(Color(nsColor: .secondarySystemFill))
        .clipShape(.capsule)
}

func warningBadge(_ text: String, _ description: String) -> some View {
    Section {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.yellow)
            VStack(alignment: .leading) {
                Text(text)
                    .font(.headline)
                Text(description)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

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

#Preview {
    HUD()
}

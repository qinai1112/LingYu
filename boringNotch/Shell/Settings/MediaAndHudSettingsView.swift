import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import LaunchAtLogin
import SwiftUI
import SwiftUIIntrospect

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

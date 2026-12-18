//
//  Constants.swift
//  boringNotch
//
//  Created by Richard Kunkli on 2024. 10. 17..
//

import SwiftUI
import Defaults

private let availableDirectories = FileManager
    .default
    .urls(for: .documentDirectory, in: .userDomainMask)
let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
let bundleIdentifier = Bundle.main.bundleIdentifier!
let appVersion = "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))"

let temporaryDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
let spacing: CGFloat = 16

struct CustomVisualizer: Codable, Hashable, Equatable, Defaults.Serializable {
    let UUID: UUID
    var name: String
    var url: URL
    var speed: CGFloat = 1.0
}

enum CalendarSelectionState: Codable, Defaults.Serializable {
    case all
    case selected(Set<String>)
}

enum HideNotchOption: String, Defaults.Serializable {
    case always
    case nowPlayingOnly
    case never
}

// Define notification names at file scope
extension Notification.Name {
    static let mediaControllerChanged = Notification.Name("mediaControllerChanged")
}

// Media controller types for selection in settings
enum MediaControllerType: String, CaseIterable, Identifiable, Defaults.Serializable {
    case nowPlaying = "Now Playing"
    case appleMusic = "Apple Music"
    case spotify = "Spotify"
    case youtubeMusic = "YouTube Music"
    
    var id: String { self.rawValue }

    var localizedTitle: String {
        switch self {
        case .nowPlaying: return "正在播放（所有应用）"
        case .appleMusic: return "Apple Music"
        case .spotify: return "Spotify"
        case .youtubeMusic: return "YouTube Music"
        }
    }
}

// Sneak peek styles for selection in settings
enum SneakPeekStyle: String, CaseIterable, Identifiable, Defaults.Serializable {
    case standard = "Default"
    case inline = "Inline"
    
    var id: String { self.rawValue }

    var localizedTitle: String {
        switch self {
        case .standard: return "默认"
        case .inline: return "内联"
        }
    }
}

// Action to perform when Option (⌥) is held while pressing media keys
enum OptionKeyAction: String, CaseIterable, Identifiable, Defaults.Serializable {
    case openSettings = "Open System Settings"
    case showHUD = "Show HUD"
    case none = "No Action"

    var id: String { self.rawValue }

    var localizedTitle: String {
        switch self {
        case .openSettings: return "打开系统设置"
        case .showHUD: return "显示 HUD 提示"
        case .none: return "无操作"
        }
    }
}

enum TranslationEngine: String, CaseIterable, Identifiable, Defaults.Serializable {
    case appleNative = "appleNative"
    case customAI = "customAI"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .appleNative: return "苹果原生离线翻译（推荐）"
        case .customAI: return "自定义 AI 接口（OpenAI 兼容）"
        }
    }

    var shortLabel: String {
        switch self {
        case .appleNative: return "苹果离线"
        case .customAI: return "AI 翻译"
        }
    }
}

enum TranslationDirection: String, CaseIterable, Identifiable, Defaults.Serializable {
    case auto = "auto"
    case enToZh = "enToZh"
    case zhToEn = "zhToEn"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .auto: return "自动互译"
        case .enToZh: return "英 → 中"
        case .zhToEn: return "中 → 英"
        }
    }

    var next: TranslationDirection {
        switch self {
        case .auto: return .enToZh
        case .enToZh: return .zhToEn
        case .zhToEn: return .auto
        }
    }
}

// MARK: - Smart Input Source Switcher Models (v4.5.0)

enum InputTargetLanguage: String, Codable, CaseIterable, Identifiable, Defaults.Serializable {
    case english = "en"
    case chinese = "zh"

    var id: String { rawValue }

    var shortBadge: String {
        switch self {
        case .english: return "EN"
        case .chinese: return "中"
        }
    }

    var localizedTitle: String {
        switch self {
        case .english: return "英文"
        case .chinese: return "中文"
        }
    }
}

enum InputHudDisplayMode: String, Codable, CaseIterable, Identifiable, Defaults.Serializable {
    case cursor = "cursor"
    case notch = "notch"
    case both = "both"
    case off = "off"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .cursor: return "光标旁轻闪（推荐）"
        case .notch: return "灵动岛胶囊轻闪"
        case .both: return "光标旁 + 灵动岛双开"
        case .off: return "静默切换（不显示提示）"
        }
    }
}

struct InputAppRule: Codable, Hashable, Identifiable, Defaults.Serializable {
    var id: String { bundleId.lowercased() }
    var bundleId: String
    var appName: String
    var target: InputTargetLanguage

    static let defaultRules: [InputAppRule] = [
        // Developer / Terminal -> English
        InputAppRule(bundleId: "com.apple.Terminal", appName: "终端 Terminal", target: .english),
        InputAppRule(bundleId: "com.googlecode.iterm2", appName: "iTerm2", target: .english),
        InputAppRule(bundleId: "dev.warp.Warp-Stable", appName: "Warp", target: .english),
        InputAppRule(bundleId: "com.microsoft.VSCode", appName: "VS Code", target: .english),
        InputAppRule(bundleId: "com.todesktop.230313mzl4w4u92", appName: "Cursor", target: .english),
        InputAppRule(bundleId: "com.apple.dt.Xcode", appName: "Xcode", target: .english),
        InputAppRule(bundleId: "com.jetbrains.intellij", appName: "IntelliJ IDEA", target: .english),
        InputAppRule(bundleId: "com.jetbrains.pycharm", appName: "PyCharm", target: .english),
        InputAppRule(bundleId: "com.jetbrains.WebStorm", appName: "WebStorm", target: .english),
        InputAppRule(bundleId: "com.jetbrains.goland", appName: "GoLand", target: .english),
        InputAppRule(bundleId: "com.jetbrains.CLion", appName: "CLion", target: .english),
        InputAppRule(bundleId: "com.google.antigravity", appName: "Antigravity", target: .english),
        InputAppRule(bundleId: "dev.zed.Zed", appName: "Zed", target: .english),
        // Chat / Docs -> Chinese
        InputAppRule(bundleId: "com.tencent.xinWeChat", appName: "微信 WeChat", target: .chinese),
        InputAppRule(bundleId: "com.tencent.qq", appName: "QQ", target: .chinese),
        InputAppRule(bundleId: "com.electron.lark", appName: "飞书 Feishu", target: .chinese),
        InputAppRule(bundleId: "com.alibaba.DingTalkMac", appName: "钉钉 DingTalk", target: .chinese),
        InputAppRule(bundleId: "com.tencent.WeWorkMac", appName: "企业微信", target: .chinese),
        InputAppRule(bundleId: "com.microsoft.Word", appName: "Microsoft Word", target: .chinese),
        InputAppRule(bundleId: "com.kingsoft.wpsoffice.mac", appName: "WPS Office", target: .chinese),
        InputAppRule(bundleId: "com.apple.Notes", appName: "备忘录 Notes", target: .chinese)
    ]
}

struct InputDomainRule: Codable, Hashable, Identifiable, Defaults.Serializable {
    var id: String { pattern.lowercased() }
    var pattern: String
    var target: InputTargetLanguage

    static let defaultRules: [InputDomainRule] = [
        InputDomainRule(pattern: "github.com", target: .english),
        InputDomainRule(pattern: "stackoverflow.com", target: .english),
        InputDomainRule(pattern: "localhost", target: .english),
        InputDomainRule(pattern: "127.0.0.1", target: .english),
        InputDomainRule(pattern: "developer.apple.com", target: .english),
        InputDomainRule(pattern: "zhihu.com", target: .chinese),
        InputDomainRule(pattern: "wx.qq.com", target: .chinese),
        InputDomainRule(pattern: "feishu.cn", target: .chinese),
        InputDomainRule(pattern: "bilibili.com", target: .chinese),
        InputDomainRule(pattern: "docs.qq.com", target: .chinese),
        InputDomainRule(pattern: "xiaohongshu.com", target: .chinese)
    ]
}

enum MultiDisplayMode: String, Defaults.Serializable, CaseIterable {
    case primary = "primary"
    case preferred = "preferred"
    case followCursor = "followCursor"
    case allDisplays = "allDisplays"

    var displayName: String {
        switch self {
        case .primary: return "锁定主屏（默认）"
        case .preferred: return "锁定指定显示器"
        case .followCursor: return "跟随鼠标所在屏幕"
        case .allDisplays: return "所有显示器同时显示"
        }
    }
}

extension Defaults.Keys {
    // MARK: General
    static let menubarIcon = Key<Bool>("menubarIcon", default: true)
    static let showOnAllDisplays = Key<Bool>("showOnAllDisplays", default: false)
    static let multiDisplayMode = Key<MultiDisplayMode>("multiDisplayMode", default: .primary)
    static let anomalyNetMonitorEnabled = Key<Bool>("anomalyNetMonitorEnabled", default: false)
    static let anomalyNetThresholdMBps = Key<Double>("anomalyNetThresholdMBps", default: 3.0)
    static let anomalyHighLoadEnabled = Key<Bool>("anomalyHighLoadEnabled", default: true)
    static let anomalyWhitelistProcesses = Key<String>("anomalyWhitelistProcesses", default: "xcodebuild,swift-frontend,clang,cargo,rustc,node,ffmpeg,obs,blender,Final Cut Pro,DaVinci Resolve")
    static let automaticallySwitchDisplay = Key<Bool>("automaticallySwitchDisplay", default: true)
    static let releaseName = Key<String>("releaseName", default: "灵屿 LingYu")
    static let autoCheckUpdates = Key<Bool>("autoCheckUpdates", default: true)
    static let lastUpdateCheckTime = Key<Double>("lastUpdateCheckTime", default: 0)
    
    // MARK: Behavior
    static let minimumHoverDuration = Key<TimeInterval>("minimumHoverDuration", default: 0.3)
    static let enableHaptics = Key<Bool>("enableHaptics", default: true)
    static let openNotchOnHover = Key<Bool>("openNotchOnHover", default: true)
    static let extendHoverArea = Key<Bool>("extendHoverArea", default: false)
    static let notchHeightMode = Key<WindowHeightMode>(
        "notchHeightMode",
        default: WindowHeightMode.matchRealNotchSize
    )
    static let nonNotchHeightMode = Key<WindowHeightMode>(
        "nonNotchHeightMode",
        default: WindowHeightMode.matchMenuBar
    )
    static let nonNotchHeight = Key<CGFloat>("nonNotchHeight", default: 32)
    static let notchHeight = Key<CGFloat>("notchHeight", default: 32)
    //static let openLastTabByDefault = Key<Bool>("openLastTabByDefault", default: false)
    static let showOnLockScreen = Key<Bool>("showOnLockScreen", default: false)
    static let hideFromScreenRecording = Key<Bool>("hideFromScreenRecording", default: false)
    
    // MARK: Appearance
    static let showEmojis = Key<Bool>("showEmojis", default: false)
    //static let alwaysShowTabs = Key<Bool>("alwaysShowTabs", default: true)
    static let showMirror = Key<Bool>("showMirror", default: false)
    static let mirrorShape = Key<MirrorShapeEnum>("mirrorShape", default: MirrorShapeEnum.rectangle)
    static let settingsIconInNotch = Key<Bool>("settingsIconInNotch", default: true)
    static let lightingEffect = Key<Bool>("lightingEffect", default: true)
    static let enableShadow = Key<Bool>("enableShadow", default: true)
    static let cornerRadiusScaling = Key<Bool>("cornerRadiusScaling", default: true)

    static let showNotHumanFace = Key<Bool>("showNotHumanFace", default: false)
    static let tileShowLabels = Key<Bool>("tileShowLabels", default: false)
    static let showCalendar = Key<Bool>("showCalendar", default: false)
    static let hideCompletedReminders = Key<Bool>("hideCompletedReminders", default: true)
    static let sliderColor = Key<SliderColorEnum>(
        "sliderUseAlbumArtColor",
        default: SliderColorEnum.white
    )
    static let playerColorTinting = Key<Bool>("playerColorTinting", default: true)
    static let useMusicVisualizer = Key<Bool>("useMusicVisualizer", default: true)
    static let customVisualizers = Key<[CustomVisualizer]>("customVisualizers", default: [])
    static let selectedVisualizer = Key<CustomVisualizer?>("selectedVisualizer", default: nil)
    
    // MARK: Gestures
    static let enableGestures = Key<Bool>("enableGestures", default: true)
    static let closeGestureEnabled = Key<Bool>("closeGestureEnabled", default: true)
    static let gestureSensitivity = Key<CGFloat>("gestureSensitivity", default: 200.0)
    
    // MARK: Media playback
    static let coloredSpectrogram = Key<Bool>("coloredSpectrogram", default: true)
    static let enableSneakPeek = Key<Bool>("enableSneakPeek", default: false)
    static let sneakPeekStyles = Key<SneakPeekStyle>("sneakPeekStyles", default: .standard)
    static let waitInterval = Key<Double>("waitInterval", default: 3)
    static let showShuffleAndRepeat = Key<Bool>("showShuffleAndRepeat", default: false)
    static let enableLyrics = Key<Bool>("enableLyrics", default: true)
    static let showClosedNotchLyrics = Key<Bool>("showClosedNotchLyrics", default: true)
    static let closedNotchLyricsWidth = Key<CGFloat>("closedNotchLyricsWidth", default: 340)
    static let enableAlbumAmbientGlow = Key<Bool>("enableAlbumAmbientGlow", default: true)
    static let enableLyricsMarquee = Key<Bool>("enableLyricsMarquee", default: true)
    static let lyricsTimeOffset = Key<Double>("lyricsTimeOffset", default: 0.0)

    // MARK: Nook X Inspired Visuals & Home Widget Dock
    static let notchSurfaceMaterial = Key<NotchSurfaceMaterial>("notchSurfaceMaterial", default: .smoked)
    static let closedLyricsDisplayMode = Key<ClosedLyricsDisplayMode>("closedLyricsDisplayMode", default: .detached)
    static let notchMinimalHeaderStyle = Key<Bool>("notchMinimalHeaderStyle", default: true)
    static let notchShowFloatingLock = Key<Bool>("notchShowFloatingLock", default: true)
    static let homeWidgetDockEnabled = Key<Bool>("homeWidgetDockEnabled", default: true)
    static let homePlayerSkin = Key<HomePlayerSkin>("homePlayerSkin", default: .cassette)
    static let homeClockSkin = Key<HomeClockSkin>("homeClockSkin", default: .saturn)
    static let homeWidgetOrder = Key<[String]>("homeWidgetOrder", default: ["player", "lyrics", "ai", "launcher", "clock", "notes", "pomodoro", "system", "shortcuts"])
    static let homeWidgetHidden = Key<[String]>("homeWidgetHidden", default: [])
    static let homeLauncherAppPaths = Key<[String]>("homeLauncherAppPaths", default: [])
    static let hasSeenFloatingLockHint = Key<Bool>("hasSeenFloatingLockHint", default: false)
    static let musicControlSlots = Key<[MusicControlButton]>(
        "musicControlSlots",
        default: MusicControlButton.defaultLayout
    )
    static let musicControlSlotLimit = Key<Int>(
        "musicControlSlotLimit",
        default: MusicControlButton.defaultLayout.count
    )
    
    // MARK: Battery
    static let showPowerStatusNotifications = Key<Bool>("showPowerStatusNotifications", default: false)
    static let showBatteryIndicator = Key<Bool>("showBatteryIndicator", default: false)
    static let showBatteryPercentage = Key<Bool>("showBatteryPercentage", default: true)
    static let showPowerStatusIcons = Key<Bool>("showPowerStatusIcons", default: true)
    
    // MARK: Downloads
    static let enableDownloadListener = Key<Bool>("enableDownloadListener", default: true)
    static let enableSafariDownloads = Key<Bool>("enableSafariDownloads", default: true)
    static let selectedDownloadIndicatorStyle = Key<DownloadIndicatorStyle>("selectedDownloadIndicatorStyle", default: DownloadIndicatorStyle.progress)
    static let selectedDownloadIconStyle = Key<DownloadIconStyle>("selectedDownloadIconStyle", default: DownloadIconStyle.onlyAppIcon)
    
    // MARK: HUD
    static let hudReplacement = Key<Bool>("hudReplacement", default: false)
    static let inlineHUD = Key<Bool>("inlineHUD", default: false)
    static let enableGradient = Key<Bool>("enableGradient", default: false)
    static let systemEventIndicatorShadow = Key<Bool>("systemEventIndicatorShadow", default: false)
    static let systemEventIndicatorUseAccent = Key<Bool>("systemEventIndicatorUseAccent", default: false)
    static let showOpenNotchHUD = Key<Bool>("showOpenNotchHUD", default: true)
    static let showOpenNotchHUDPercentage = Key<Bool>("showOpenNotchHUDPercentage", default: true)
    static let showClosedNotchHUDPercentage = Key<Bool>("showClosedNotchHUDPercentage", default: false)
    // Option key modifier behaviour for media keys
    static let optionKeyAction = Key<OptionKeyAction>("optionKeyAction", default: OptionKeyAction.openSettings)
    
    // MARK: Shelf
    static let boringShelf = Key<Bool>("boringShelf", default: true)
    static let openShelfByDefault = Key<Bool>("openShelfByDefault", default: false)
    static let shelfTapToOpen = Key<Bool>("shelfTapToOpen", default: true)
    static let quickShareProvider = Key<String>("quickShareProvider", default: QuickShareProvider.defaultProvider.id)
    static let copyOnDrag = Key<Bool>("copyOnDrag", default: false)
    static let autoRemoveShelfItems = Key<Bool>("autoRemoveShelfItems", default: false)
    static let expandedDragDetection = Key<Bool>("expandedDragDetection", default: true)

    // MARK: Screenshots
    static let enableScreenshotCapture = Key<Bool>("enableScreenshotCapture", default: true)
    static let screenshotShowIngestionAnimation = Key<Bool>("screenshotShowIngestionAnimation", default: true)
    static let screenshotAutoCopy = Key<Bool>("screenshotAutoCopy", default: false)
    static let screenshotRemoveAfterDrag = Key<Bool>("screenshotRemoveAfterDrag", default: false)
    static let screenshotMaxCount = Key<Int>("screenshotMaxCount", default: 50)

    // MARK: Screen Recording
    static let recordingFPS = Key<Int>("recordingFPS", default: 144)
    static let recordingResolutionMaxHeight = Key<Int>("recordingResolutionMaxHeight", default: 0) // 0 = 原画, 1080 = 1080p
    static let recordingCaptureSystemAudio = Key<Bool>("recordingCaptureSystemAudio", default: true)
    static let recordingCaptureMicrophone = Key<Bool>("recordingCaptureMicrophone", default: false)
    static let recordingClickHighlight = Key<Bool>("recordingClickHighlight", default: false)
    static let recordingCountdownSeconds = Key<Int>("recordingCountdownSeconds", default: 0)
    static let recordingAutoOpenEditor = Key<Bool>("recordingAutoOpenEditor", default: false)
    static let recordingMaxCount = Key<Int>("recordingMaxCount", default: 10)
    static let captureTabSubMode = Key<String>("captureTabSubMode", default: "screenshots")

    // MARK: Translation
    static let translationEngine = Key<TranslationEngine>("translationEngine", default: .appleNative)
    static let translationDirection = Key<TranslationDirection>("translationDirection", default: .auto)
    static let translationAIBaseURL = Key<String>("translationAIBaseURL", default: "https://api.deepseek.com/v1")
    static let translationAIModel = Key<String>("translationAIModel", default: "deepseek-chat")
    static let saveTranslationHistory = Key<Bool>("saveTranslationHistory", default: true)
    // Legacy key, read only for migration into Keychain.
    static let translationAIAPIKey = Key<String>("translationAIAPIKey", default: "")
    static let translationLastSourceText = Key<String>("translationLastSourceText", default: "")
    static let translationLastTranslatedText = Key<String>("translationLastTranslatedText", default: "")
    static let translationLastPairLabel = Key<String>("translationLastPairLabel", default: "英 → 中")
    static let translationLastTargetIsChinese = Key<Bool>("translationLastTargetIsChinese", default: true)
    static let keepNotchOpenInTranslation = Key<Bool>("keepNotchOpenInTranslation", default: true)

    // MARK: Clipboard History
    static let enableClipboardHistory = Key<Bool>("enableClipboardHistory", default: true)
    static let clipboardHistoryMaxCount = Key<Int>("clipboardHistoryMaxCount", default: 50)

    // MARK: Cross-Device Software KVM (LINGYU_KVM_V1)
    static let kvmEnabled = Key<Bool>("kvmEnabled", default: true)
    static let kvmLinkDisplaySwitch = Key<Bool>("kvmLinkDisplaySwitch", default: true)
    static let kvmLocalInputSource = Key<Int>("kvmLocalInputSource", default: 0x11) // Default HDMI 1 on Mac
    static let kvmRemoteInputSource = Key<Int>("kvmRemoteInputSource", default: 0x0F) // Default DP (Windows) on Mac
    static let kvmSyncClipboard = Key<Bool>("kvmSyncClipboard", default: true)
    static let kvmMapCmdToCtrl = Key<Bool>("kvmMapCmdToCtrl", default: true)
    static let kvmInvertScroll = Key<Bool>("kvmInvertScroll", default: true)
    static let kvmTrustedPeersJSON = Key<String>("kvmTrustedPeersJSON", default: "{}")
    static let kvmPreferredPeerId = Key<String>("kvmPreferredPeerId", default: "")
    static let kvmOnlyPairedMode = Key<Bool>("kvmOnlyPairedMode", default: false)
    static let transferOnlyPairedPeers = Key<Bool>("transferOnlyPairedPeers", default: false)

    // MARK: Calculator & Converter
    static let calculatorLastInput = Key<String>("calculatorLastInput", default: "")
    static let calculatorCachedRatesJSON = Key<String>("calculatorCachedRatesJSON", default: "")
    static let calculatorCachedRatesDate = Key<Double>("calculatorCachedRatesDate", default: 0)

    // MARK: Smart Input Source Switcher (v4.5.0)
    static let smartInputSourceEnabled = Key<Bool>("smartInputSourceEnabled", default: true)
    static let smartInputHudMode = Key<InputHudDisplayMode>("smartInputHudMode", default: .cursor)
    static let smartInputShowHudOnManualSwitch = Key<Bool>("smartInputShowHudOnManualSwitch", default: true)
    static let smartInputAutoRemember = Key<Bool>("smartInputAutoRemember", default: true)
    static let smartInputEnableBrowserDomains = Key<Bool>("smartInputEnableBrowserDomains", default: true)
    static let smartInputPreferredChineseId = Key<String>("smartInputPreferredChineseId", default: "")
    static let smartInputPreferredEnglishId = Key<String>("smartInputPreferredEnglishId", default: "")
    static let smartInputAppRules = Key<[InputAppRule]>("smartInputAppRules", default: InputAppRule.defaultRules)
    static let smartInputDomainRules = Key<[InputDomainRule]>("smartInputDomainRules", default: InputDomainRule.defaultRules)
    
    // MARK: Calendar
    static let calendarSelectionState = Key<CalendarSelectionState>("calendarSelectionState", default: .all)
    static let hideAllDayEvents = Key<Bool>("hideAllDayEvents", default: false)
    static let showFullEventTitles = Key<Bool>("showFullEventTitles", default: false)
    static let autoScrollToNextEvent = Key<Bool>("autoScrollToNextEvent", default: true)
    
    // MARK: Fullscreen Media Detection
    static let hideNotchOption = Key<HideNotchOption>("hideNotchOption", default: .nowPlayingOnly)
    
    // MARK: Media Controller
    static let mediaController = Key<MediaControllerType>("mediaController", default: defaultMediaController)
    static let ignoredMediaApps = Key<[String]>("ignoredMediaApps", default: [])
    static let ignoredMediaAppLabels = Key<[String: String]>("ignoredMediaAppLabels", default: [:])
    
    // MARK: Advanced Settings
    static let useCustomAccentColor = Key<Bool>("useCustomAccentColor", default: false)
    static let customAccentColorData = Key<Data?>("customAccentColorData", default: nil)
    // Show or hide the title bar
    static let hideTitleBar = Key<Bool>("hideTitleBar", default: true)
    
    // Helper to determine the default media controller based on NowPlaying deprecation status
    static var defaultMediaController: MediaControllerType {
        if MusicManager.shared.isNowPlayingDeprecated {
            return .appleMusic
        } else {
            return .nowPlaying
        }
    }

    static let didClearLegacyURLCacheV1 = Key<Bool>("didClearLegacyURLCache_v1", default: false)

    // MARK: AI Quota Dashboard (Self-contained)
    static let aiQuotaEnabled = Key<Bool>("aiQuotaEnabled", default: true)
    static let aiQuotaShowRemaining = Key<Bool>("aiQuotaShowRemaining", default: true)
    static let aiQuotaAlertEnabled = Key<Bool>("aiQuotaAlertEnabled", default: true)
    static let aiQuotaRestoredAlertEnabled = Key<Bool>("aiQuotaRestoredAlertEnabled", default: true)
    static let aiQuotaAlertThreshold = Key<Int>("aiQuotaAlertThreshold", default: 10)
    static let aiQuotaShowIdleMiniRings = Key<Bool>("aiQuotaShowIdleMiniRings", default: false)
    static let aiQuotaRefreshIntervalMinutes = Key<Int>("aiQuotaRefreshIntervalMinutes", default: 3)

    // MARK: AI Edge HUD (Agent-HUD-style Screen-Edge Dock)
    static let aiEdgeHudEnabled = Key<Bool>("aiEdgeHudEnabled", default: true)
    static let aiEdgeHudStyle = Key<String>("aiEdgeHudStyle", default: "glowBar") // "glowBar" | "iconRail"
    static let aiEdgeHudSide = Key<String>("aiEdgeHudSide", default: "left")      // "left" | "right"
    static let aiEdgeHudVerticalRatio = Key<Double>("aiEdgeHudVerticalRatio", default: 0.46)
    static let aiEdgeHudShowPercent = Key<Bool>("aiEdgeHudShowPercent", default: false)
    static let aiEdgeHudShowAgents = Key<Bool>("aiEdgeHudShowAgents", default: true)
    static let aiEdgeHudHideInFullscreen = Key<Bool>("aiEdgeHudHideInFullscreen", default: true)
    static let aiEdgeHudSize = Key<AiEdgeHudSizePreset>("aiEdgeHudSize", default: .standard)

    // MARK: Notch Expanded Size Preset
    static let notchExpandedSize = Key<NotchExpandedSizePreset>("notchExpandedSize", default: .standard)

    // MARK: Live Activity Local HTTP API & GitHub CI Monitor (Phase 2)
    static let liveActivityApiEnabled = Key<Bool>("liveActivityApiEnabled", default: true)
    static let liveActivityApiPort = Key<Int>("liveActivityApiPort", default: 19388)
    static let githubCiMonitorEnabled = Key<Bool>("githubCiMonitorEnabled", default: false)
    static let githubCiRepos = Key<String>("githubCiRepos", default: "")

    // MARK: AI Coding Agent Live Capsules (Phase 3)
    static let codingAgentMonitorEnabled = Key<Bool>("codingAgentMonitorEnabled", default: true)
    static let claudeInlineApprovalEnabled = Key<Bool>("claudeInlineApprovalEnabled", default: true)

    // MARK: Closed Notch Micro-Widgets (Dual Slots & Center/Right Capsule Customization)
    static let closedNotchCenterStyle = Key<ClosedNotchCenterStyle>("closedNotchCenterStyle", default: .floatingCapsule)
    static let closedNotchCenterMicroWidget = Key<ClosedNotchMicroWidget>("closedNotchCenterMicroWidget", default: .clock)
    static let closedNotchLeftMicroWidget = Key<ClosedNotchMicroWidget>("closedNotchLeftMicroWidget", default: .aiTodayTokens)
    static let closedNotchRightMicroWidget = Key<ClosedNotchMicroWidget>("closedNotchRightMicroWidget", default: .aiTodayCost)
    static let closedNotchRightCapsuleIndependent = Key<Bool>("closedNotchRightCapsuleIndependent", default: false)
    static let closedNotchRightCapsuleLeftWidget = Key<ClosedNotchMicroWidget>("closedNotchRightCapsuleLeftWidget", default: .aiTodayTokens)
    static let closedNotchRightCapsuleRightWidget = Key<ClosedNotchMicroWidget>("closedNotchRightCapsuleRightWidget", default: .aiTodayCost)
}

enum NotchExpandedSizePreset: String, CaseIterable, Defaults.Serializable, Identifiable {
    case standard = "standard"
    case large = "large"
    case extraLarge = "extraLarge"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: return "标准"
        case .large: return "大号"
        case .extraLarge: return "超大"
        }
    }

    var openSize: CGSize {
        switch self {
        case .standard: return CGSize(width: 668, height: 190)
        case .large: return CGSize(width: 760, height: 220)
        case .extraLarge: return CGSize(width: 860, height: 252)
        }
    }

    /// Concentric outer bottom corner radius (Apple concentric formula: cardRadius = outerRadius - padding).
    var outerBottomCornerRadius: CGFloat {
        switch self {
        case .standard: return 26
        case .large: return 28
        case .extraLarge: return 30
        }
    }

    var cardCornerRadius: CGFloat {
        switch self {
        case .standard: return 16
        case .large: return 18
        case .extraLarge: return 20
        }
    }

    var innerControlCornerRadius: CGFloat {
        switch self {
        case .standard: return 10
        case .large: return 11
        case .extraLarge: return 12
        }
    }
}

enum AiEdgeHudSizePreset: String, CaseIterable, Defaults.Serializable, Identifiable {
    case standard = "standard"
    case large = "large"
    case extraLarge = "extraLarge"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: return "标准"
        case .large: return "大号"
        case .extraLarge: return "超大"
        }
    }

    var scaleFactor: CGFloat {
        switch self {
        case .standard: return 1.0
        case .large: return 1.18
        case .extraLarge: return 1.36
        }
    }
}

enum NotchSurfaceMaterial: String, CaseIterable, Defaults.Serializable, Identifiable {
    case pure = "pure"
    case smoked = "smoked"
    case liquid = "liquid"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pure: return "纯黑经典"
        case .smoked: return "烟熏毛玻璃"
        case .liquid: return "液态玻璃"
        }
    }
}

enum ClosedLyricsDisplayMode: String, CaseIterable, Defaults.Serializable, Identifiable {
    case detached = "detached"
    case merged = "merged"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .detached: return "左右对称双副岛"
        case .merged: return "合并在主岛内"
        }
    }
}

enum HomePlayerSkin: String, CaseIterable, Defaults.Serializable, Identifiable {
    case cassette = "cassette"
    case album = "album"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cassette: return "复古磁带机"
        case .album: return "极简专辑"
        }
    }
}

enum HomeClockSkin: String, CaseIterable, Defaults.Serializable, Identifiable {
    case saturn = "saturn"
    case sky = "sky"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .saturn: return "星空土星"
        case .sky: return "晴朗天空"
        }
    }
}

enum ClosedNotchCenterStyle: String, CaseIterable, Defaults.Serializable, Identifiable {
    case floatingCapsule = "floatingCapsule"
    case topNotch = "topNotch"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .floatingCapsule: return "悬浮胶囊（推荐）"
        case .topNotch: return "贴顶刘海"
        }
    }
}

enum ClosedNotchMicroWidget: String, CaseIterable, Defaults.Serializable, Identifiable {
    case aiTodayTokens = "aiTodayTokens"
    case aiTodayCost = "aiTodayCost"
    case aiLowestQuota = "aiLowestQuota"
    case clock = "clock"
    case dateClock = "dateClock"
    case netSpeed = "netSpeed"
    case cpuUsage = "cpuUsage"
    case memoryUsage = "memoryUsage"
    case activeInputSource = "activeInputSource"
    case clipboardCount = "clipboardCount"
    case pendingNotes = "pendingNotes"
    case pomodoro = "pomodoro"
    case dayProgress = "dayProgress"
    case weekProgress = "weekProgress"
    case yearProgress = "yearProgress"
    case none = "none"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .aiTodayTokens: return "AI 今日 Tokens"
        case .aiTodayCost: return "AI 今日花费"
        case .aiLowestQuota: return "AI 最低额度"
        case .clock: return "极简时钟"
        case .dateClock: return "日期与时间"
        case .netSpeed: return "实时网速 ↑↓"
        case .cpuUsage: return "CPU 占用"
        case .memoryUsage: return "内存占用"
        case .activeInputSource: return "当前输入法"
        case .clipboardCount: return "剪贴板条目数"
        case .pendingNotes: return "待办便签数"
        case .pomodoro: return "番茄倒计时"
        case .dayProgress: return "今日进度条"
        case .weekProgress: return "本周进度条"
        case .yearProgress: return "今年进度条"
        case .none: return "留白（不显示）"
        }
    }
}

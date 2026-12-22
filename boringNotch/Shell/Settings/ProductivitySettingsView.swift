import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import LaunchAtLogin
import SwiftUI
import SwiftUIIntrospect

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

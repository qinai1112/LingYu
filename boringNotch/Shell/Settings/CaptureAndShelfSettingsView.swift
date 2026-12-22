import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import LaunchAtLogin
import SwiftUI
import SwiftUIIntrospect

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

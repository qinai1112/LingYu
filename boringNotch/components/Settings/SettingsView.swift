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
        .navigationTitle(groups.lazy.flatMap { $0.pages }.first { $0.id == selectedTab }?.title ?? "灵屿设置")
        .formStyle(.grouped)
        .frame(minWidth: 760, idealWidth: 840, maxWidth: .infinity, minHeight: 520)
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

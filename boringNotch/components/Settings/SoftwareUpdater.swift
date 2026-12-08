//
//  SoftwareUpdater.swift
//  boringNotch
//
//  Lightweight GitHub Releases update checker for LingYu (qinai1112/LingYu).
//

import AppKit
import Defaults
import SwiftUI

struct LingYuReleaseInfo: Sendable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let releasePageURL: URL
    let macDmgURL: URL?
}

@MainActor
final class LingYuUpdateManager: ObservableObject {
    static let shared = LingYuUpdateManager()

    static let repoReleasesAPI = URL(string: "https://api.github.com/repos/qinai1112/LingYu/releases/latest")!
    static let repoReleasesPage = URL(string: "https://github.com/qinai1112/LingYu/releases/latest")!

    @Published private(set) var isChecking: Bool = false
    @Published private(set) var latestRelease: LingYuReleaseInfo?
    @Published private(set) var hasUpdateAvailable: Bool = false
    @Published private(set) var statusMessage: String = ""

    private init() {}

    var currentVersion: String {
        Bundle.main.releaseVersionNumber ?? "4.2.0"
    }

    func checkOnLaunchIfNeeded() {
        guard Defaults[.autoCheckUpdates] else { return }
        let now = Date().timeIntervalSince1970
        let last = Defaults[.lastUpdateCheckTime]
        // Silent check at most once every 24 hours
        guard now - last >= 24 * 3600 else { return }
        Task {
            try? await Task.sleep(for: .seconds(6))
            await checkForUpdates(interactive: false)
        }
    }

    func checkForUpdates(interactive: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        if interactive {
            statusMessage = "正在检查灵屿最新版本…"
        }
        defer { isChecking = false }

        do {
            var req = URLRequest(url: Self.repoReleasesAPI, timeoutInterval: 12)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("LingYu-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                if interactive {
                    statusMessage = "检查更新失败（HTTP \(code)），请稍后重试"
                    showSimpleAlert(title: "检查更新失败", message: "无法连接 GitHub Releases（状态码 \(code)）。你也可以稍后再试或直接访问项目发布页。", openReleasesButton: true)
                }
                return
            }

            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = obj["tag_name"] as? String else {
                if interactive {
                    statusMessage = "未能解析版本信息"
                }
                return
            }

            Defaults[.lastUpdateCheckTime] = Date().timeIntervalSince1970

            let normalizedRemote = Self.normalizeVersion(tag)
            let normalizedLocal = Self.normalizeVersion(currentVersion)
            let pageURL = (obj["html_url"] as? String).flatMap(URL.init(string:)) ?? Self.repoReleasesPage
            let title = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? tag
            let body = (obj["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            var dmgURL: URL?
            if let assets = obj["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String,
                       name.lowercased().hasSuffix(".dmg"),
                       let dl = asset["browser_download_url"] as? String,
                       let url = URL(string: dl) {
                        dmgURL = url
                        break
                    }
                }
            }

            let info = LingYuReleaseInfo(
                tagName: tag,
                version: normalizedRemote,
                title: title,
                notes: body,
                releasePageURL: pageURL,
                macDmgURL: dmgURL
            )
            latestRelease = info

            if Self.isRemoteNewer(remote: normalizedRemote, local: normalizedLocal) {
                hasUpdateAvailable = true
                statusMessage = "发现新版本 \(tag)"
                presentUpdateDialog(info)
            } else {
                hasUpdateAvailable = false
                statusMessage = "当前已是最新版本（v\(normalizedLocal)）"
                if interactive {
                    showSimpleAlert(
                        title: "已是最新版本",
                        message: "当前安装的灵屿 v\(normalizedLocal) 已是最新版（远端最新：\(tag)）。",
                        openReleasesButton: false
                    )
                }
            }
        } catch {
            if interactive {
                statusMessage = "检查更新失败：\(error.localizedDescription)"
                showSimpleAlert(
                    title: "检查更新失败",
                    message: "网络请求失败：\(error.localizedDescription)\n请检查网络连接或代理设置。",
                    openReleasesButton: true
                )
            }
        }
    }

    func openDownloadForLatest() {
        if let url = latestRelease?.macDmgURL ?? latestRelease?.releasePageURL {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(Self.repoReleasesPage)
        }
    }

    private func presentUpdateDialog(_ info: LingYuReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "发现灵屿新版本 \(info.tagName)"

        let cleanNotes = info.notes
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(12)
            .joined(separator: "\n")
        let summary = cleanNotes.isEmpty ? "包含最新功能优化与问题修复。" : cleanNotes
        alert.informativeText = "当前版本：v\(currentVersion) → 最新版本：\(info.tagName)\n\n\(summary)\n\n提示：下载新 DMG 替换应用后，如辅助功能失效请在系统设置中重新勾选灵屿。"

        if info.macDmgURL != nil {
            alert.addButton(withTitle: "下载 macOS 安装包 (DMG)")
            alert.addButton(withTitle: "查看更新详情")
            alert.addButton(withTitle: "稍后提醒")
        } else {
            alert.addButton(withTitle: "前往 GitHub 下载")
            alert.addButton(withTitle: "稍后提醒")
        }

        let response = alert.runModal()
        if info.macDmgURL != nil {
            if response == .alertFirstButtonReturn, let dmg = info.macDmgURL {
                NSWorkspace.shared.open(dmg)
            } else if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(info.releasePageURL)
            }
        } else if response == .alertFirstButtonReturn {
            NSWorkspace.shared.open(info.releasePageURL)
        }
    }

    private func showSimpleAlert(title: String, message: String, openReleasesButton: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        if openReleasesButton {
            alert.addButton(withTitle: "打开发布页")
        }
        let res = alert.runModal()
        if openReleasesButton && res == .alertSecondButtonReturn {
            NSWorkspace.shared.open(Self.repoReleasesPage)
        }
    }

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        return s
    }

    nonisolated static func isRemoteNewer(remote: String, local: String) -> Bool {
        let rParts = remote.split(separator: ".").map { Int($0) ?? 0 }
        let lParts = local.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(rParts.count, lParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let lv = i < lParts.count ? lParts[i] : 0
            if rv != lv {
                return rv > lv
            }
        }
        return false
    }
}

struct CheckForUpdatesView: View {
    @ObservedObject private var updateManager = LingYuUpdateManager.shared

    var body: some View {
        Button(updateManager.isChecking ? "正在检查更新…" : "检查更新…") {
            Task {
                await updateManager.checkForUpdates(interactive: true)
            }
        }
        .disabled(updateManager.isChecking)
    }
}

struct UpdaterSettingsView: View {
    @ObservedObject private var updateManager = LingYuUpdateManager.shared
    @Default(.autoCheckUpdates) private var autoCheckUpdates

    var body: some View {
        Section {
            Toggle("每天启动时自动检查 GitHub 新版本", isOn: $autoCheckUpdates)

            HStack {
                if !updateManager.statusMessage.isEmpty {
                    Text(updateManager.statusMessage)
                        .font(.caption)
                        .foregroundStyle(updateManager.hasUpdateAvailable ? .green : .secondary)
                } else {
                    Text("通过 GitHub Releases 检测灵屿（qinai1112/LingYu）官方更新")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if updateManager.hasUpdateAvailable {
                    Button("立即下载") {
                        updateManager.openDownloadForLatest()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                Button(updateManager.isChecking ? "检查中…" : "立即检查") {
                    Task {
                        await updateManager.checkForUpdates(interactive: true)
                    }
                }
                .disabled(updateManager.isChecking)
                .controlSize(.small)
            }
        } header: {
            Text("软件更新")
        }
    }
}

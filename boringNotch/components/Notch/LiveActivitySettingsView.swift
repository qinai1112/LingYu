//
//  LiveActivitySettingsView.swift
//  boringNotch
//
//  Settings tab for Phase 2 Local Live Activity HTTP API & GitHub Actions CI Monitor.
//

import AppKit
import Defaults
import SwiftUI

struct LiveActivitySettingsView: View {
    @Default(.liveActivityApiEnabled) private var apiEnabled
    @Default(.githubCiMonitorEnabled) private var ciEnabled
    @ObservedObject private var apiServer = LocalLiveActivityServer.shared
    @ObservedObject private var ciMonitor = GitHubCiMonitorManager.shared
    @ObservedObject private var hub = LiveActivityHub.shared

    @State private var newRepoInput: String = ""
    @State private var patInput: String = ""
    @State private var copiedCurlToast: Bool = false
    @State private var connectionResult: String = ""
    @State private var isTestingConnection: Bool = false

    var body: some View {
        Form {
            Section {
                Toggle("启用本地 Live Activity HTTP API（仅限 127.0.0.1）", isOn: $apiEnabled)

                if apiEnabled {
                    HStack {
                        Circle()
                            .fill(apiServer.isRunning ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(apiServer.isRunning ? "监听中：127.0.0.1:\(apiServer.activePort)" : "正在启动…")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        if apiServer.discoveryFileWritten {
                            Text("~/.lingyu/api.json (0600)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let err = apiServer.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    HStack(spacing: 10) {
                        Button("发送测试胶囊") {
                            apiServer.sendSelfTestActivity()
                        }
                        Button(copiedCurlToast ? "已复制 curl 命令 ✓" : "复制 curl 示例") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(apiServer.sampleCurlCommand(), forType: .string)
                            copiedCurlToast = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                copiedCurlToast = false
                            }
                        }
                        Spacer()
                        Text("当前外部活动：\(hub.externalActivities.count)/\(LiveActivityHub.maxExternalActivities)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("本地实时活动 API")
            } footer: {
                Text("仅允许本机进程凭随机 Bearer Token 调用，自动拦截跨站网页与非 127.0.0.1 请求，外部动作仅开放白名单操作。")
            }

            Section {
                Toggle("启用 GitHub Actions 云端编译监控", isOn: $ciEnabled)

                if ciEnabled {
                    HStack {
                        Text("鉴权来源")
                        Spacer()
                        Text(ciMonitor.authSourceLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        SecureField("可选：填入只读 PAT（留空自动复用本机 gh auth token）", text: $patInput)
                            .textFieldStyle(.roundedBorder)
                        Button("保存") {
                            ciMonitor.saveCustomPat(patInput)
                            patInput = ""
                        }
                        .disabled(patInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if ciMonitor.hasCustomPat {
                            Button("清除") {
                                ciMonitor.clearCustomPat()
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("添加监控仓库（如 qinai1112/LingYu）", text: $newRepoInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                if ciMonitor.addRepo(newRepoInput) {
                                    newRepoInput = ""
                                }
                            }
                        Button("添加") {
                            if ciMonitor.addRepo(newRepoInput) {
                                newRepoInput = ""
                            }
                        }
                        .disabled(newRepoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if ciMonitor.parsedRepos.isEmpty {
                        HStack {
                            Text("快捷添加：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("+ qinai1112/LingYu") {
                                _ = ciMonitor.addRepo("qinai1112/LingYu")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else {
                        ForEach(ciMonitor.parsedRepos, id: \.self) { repo in
                            HStack {
                                Image(systemName: "hammer.fill")
                                    .foregroundStyle(.blue)
                                Text(repo)
                                    .font(.system(size: 12.5, design: .monospaced))
                                Spacer()
                                Button(role: .destructive) {
                                    ciMonitor.removeRepo(repo)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button(isTestingConnection ? "检测中…" : "测试 GitHub 连接") {
                            isTestingConnection = true
                            Task {
                                connectionResult = await ciMonitor.testConnection()
                                isTestingConnection = false
                            }
                        }
                        .disabled(isTestingConnection)

                        Button("立即检查编译") {
                            ciMonitor.wakeNow(reason: "settings_button")
                        }
                        .disabled(ciMonitor.parsedRepos.isEmpty)

                        Spacer()
                        Text(ciMonitor.lastStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if !connectionResult.isEmpty {
                        Text(connectionResult)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("GitHub Actions 云端编译监控")
            } footer: {
                Text("按单次提交自动合并 macOS 与 Windows 等多条并发 Workflow，空闲期采用 ETag 零配额轮询并在锁屏时自动休眠。")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("实时动态")
    }
}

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
    @Default(.codingAgentMonitorEnabled) private var agentEnabled
    @Default(.claudeInlineApprovalEnabled) private var claudeApprovalEnabled
    @Default(.anomalyNetMonitorEnabled) private var anomalyNetEnabled
    @Default(.anomalyNetThresholdMBps) private var anomalyNetThreshold
    @Default(.anomalyHighLoadEnabled) private var anomalyHighLoadEnabled
    @Default(.anomalyWhitelistProcesses) private var anomalyWhitelist
    @ObservedObject private var anomalyMonitor = SystemAnomalyMonitorManager.shared
    @ObservedObject private var apiServer = LocalLiveActivityServer.shared
    @ObservedObject private var ciMonitor = GitHubCiMonitorManager.shared
    @ObservedObject private var agentMonitor = CodingAgentMonitorManager.shared
    @ObservedObject private var hub = LiveActivityHub.shared

    @State private var newRepoInput: String = ""
    @State private var patInput: String = ""
    @State private var copiedCurlToast: Bool = false
    @State private var longTaskInstalled: Bool = false
    @State private var longTaskMessage: String = ""
    @State private var copiedLyrun: Bool = false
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

            Section {
                Toggle("启用 Antigravity / Codex 实时状态监听", isOn: $agentEnabled)

                Toggle("Claude Code 胶囊内直接审批（允许 / 拒绝）", isOn: $claudeApprovalEnabled)

                HStack {
                    Circle()
                        .fill(agentMonitor.claudeHooksInstalled ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text(agentMonitor.claudeHooksInstalled ? "Claude Code Hooks 已安装" : "Claude Code Hooks 未安装")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Button(agentMonitor.claudeHooksInstalled ? "更新 Hooks" : "一键安装 Hooks") {
                        Task { await agentMonitor.installClaudeHooks() }
                    }
                    if agentMonitor.claudeHooksInstalled {
                        Button("卸载", role: .destructive) {
                            Task { await agentMonitor.uninstallClaudeHooks() }
                        }
                    }
                }

                if !agentMonitor.lastHookMessage.isEmpty {
                    Text(agentMonitor.lastHookMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("AI Coding Agent 实时胶囊")
            } footer: {
                Text("Antigravity 和 Codex 从最新日志末尾读取最多 128 KiB，按整轮任务计时。已装过 Claude Code Hooks 的用户请点「更新 Hooks」，从提交提示词开始计时。")
            }

            Section {
                HStack {
                    Circle()
                        .fill(longTaskInstalled ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text(longTaskInstalled ? "zsh 包装命令 lyrun 已安装" : "zsh 包装命令 lyrun 未安装")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Button(copiedLyrun ? "已复制 ✓" : "复制示例") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("lyrun \"编译项目\" make -j8", forType: .string)
                        copiedLyrun = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedLyrun = false }
                    }
                    Button(longTaskInstalled ? "更新 lyrun" : "一键安装 lyrun") {
                        Task {
                            let err = await XPCHelperClient.shared.installLongTaskWrapper()
                            longTaskInstalled = await XPCHelperClient.shared.getLongTaskWrapperStatus()
                            longTaskMessage = err ?? "已写入 ~/.zshrc（新开终端或执行 source ~/.zshrc 生效）"
                        }
                    }
                    if longTaskInstalled {
                        Button("卸载", role: .destructive) {
                            Task {
                                let ok = await XPCHelperClient.shared.uninstallLongTaskWrapper()
                                longTaskInstalled = await XPCHelperClient.shared.getLongTaskWrapperStatus()
                                longTaskMessage = ok ? "已从 ~/.zshrc 干净移除 lyrun" : "卸载失败"
                            }
                        }
                    }
                }

                if !longTaskMessage.isEmpty {
                    Text(longTaskMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("长任务完成提醒（zsh 包装命令）")
            } footer: {
                Text("用法：lyrun \"训练模型\" python train.py。运行期间每 30 秒自动续期不超时，结束按退出码变绿/变红并支持一键切回终端；隐私严格仅上报自定义名称、起止时间与退出码，绝不采集任何命令参数。")
            }

            Section {
                Toggle("大流量实时网速感知（平时完全隐藏，满速时露头）", isOn: $anomalyNetEnabled)

                if anomalyNetEnabled {
                    Picker("触发网速阈值", selection: $anomalyNetThreshold) {
                        Text("1 MB/s").tag(1.0)
                        Text("3 MB/s（推荐）").tag(3.0)
                        Text("5 MB/s").tag(5.0)
                        Text("10 MB/s").tag(10.0)
                    }
                    .pickerStyle(.segmented)
                }

                Toggle("高 CPU / 内存防卡死预警（CPU > 85% 持续 30s 或内存 > 90%）", isOn: $anomalyHighLoadEnabled)

                if anomalyHighLoadEnabled {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("免打扰进程白名单（逗号分隔，如编译/剪辑工具）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("xcodebuild,ffmpeg,obs...", text: $anomalyWhitelist)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                }

                Text(anomalyMonitor.lastStatusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("异常感知型网速与卡顿救星")
            } footer: {
                Text("绝不做常驻占屏监控：网速回落 5 秒后自动收回；高负载预警同一进程 10 分钟内仅提示一次，结束进程前需弹窗二次确认且严禁误杀系统核心进程。")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("实时动态")
        .onAppear {
            Task {
                longTaskInstalled = await XPCHelperClient.shared.getLongTaskWrapperStatus()
            }
            Task { await agentMonitor.refreshClaudeHooksStatus() }
        }
    }
}

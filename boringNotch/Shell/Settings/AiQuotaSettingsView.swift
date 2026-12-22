import AppKit
import Defaults
import SwiftUI
import WebKit

// MARK: - Settings View ("AI 额度")

struct AiQuotaSettingsView: View {
    @ObservedObject var manager = AiQuotaManager.shared
    @Default(.aiQuotaEnabled) var aiQuotaEnabled
    @Default(.aiQuotaShowRemaining) var showRemaining
    @Default(.aiQuotaAlertEnabled) var alertEnabled
    @Default(.aiQuotaRestoredAlertEnabled) var restoredAlertEnabled
    @Default(.aiQuotaAlertThreshold) var alertThreshold
    @Default(.aiQuotaShowIdleMiniRings) var showIdleMiniRings
    @Default(.aiQuotaRefreshIntervalMinutes) var refreshInterval
    @Default(.aiEdgeHudEnabled) var edgeHudEnabled
    @Default(.aiEdgeHudStyle) var edgeHudStyle
    @Default(.aiEdgeHudSide) var edgeHudSide
    @Default(.aiEdgeHudShowPercent) var edgeHudShowPercent
    @Default(.aiEdgeHudShowAgents) var edgeHudShowAgents
    @Default(.aiEdgeHudHideInFullscreen) var edgeHudHideInFullscreen
    @Default(.aiEdgeHudSize) var edgeHudSize

    @State private var draftKeys: [String: String] = [:]
    @State private var draftBaseUrls: [String: String] = [:]
    @State private var renamingAccountKey: String? = nil
    @State private var renameDraft: String = ""
    @State private var showGeminiLoginSheet: Bool = false
    @State private var showManualCookieBox: Bool = false
    @State private var claudeOAuthSession: (verifier: String, state: String)? = nil
    @State private var claudeAuthCodeDraft: String = ""
    @State private var claudeAccountLabelDraft: String = ""
    @State private var manualAccountExpandedProvider: String? = nil
    @State private var manualAccountLabelDraft: String = ""
    @State private var manualAccountCredDraft: String = ""

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 额度仪表盘", isOn: $aiQuotaEnabled)
                Text("100% 灵屿内置独立采集（含今日 / 近30天 / 历史全部离线账单）。关闭后将彻底停止后台探测与网络请求，并自动隐藏视听控制台中的「AI 额度」页签。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("总开关")
            }

            if aiQuotaEnabled {
                Section {
                    Picker("圆环数值显示", selection: $showRemaining) {
                        Text("剩余电量 %（苹果电量风，推荐）").tag(true)
                        Text("已用比例 %").tag(false)
                    }

                    Picker("自动刷新间隔", selection: $refreshInterval) {
                        Text("每 2 分钟").tag(2)
                        Text("每 3 分钟（推荐）").tag(3)
                        Text("每 5 分钟").tag(5)
                        Text("每 10 分钟").tag(10)
                        Text("仅手动刷新").tag(0)
                    }

                    Toggle("低额度自动弹出收起态预警", isOn: $alertEnabled)

                    if alertEnabled {
                        Picker("低额度变红与预警阈值", selection: $alertThreshold) {
                            Text("剩余 ≤ 10%（推荐）").tag(10)
                            Text("剩余 ≤ 15%").tag(15)
                            Text("剩余 ≤ 20%").tag(20)
                            Text("剩余 ≤ 30%").tag(30)
                        }
                    }

                    Toggle("额度重置回满 100% 时轻量提醒", isOn: $restoredAlertEnabled)

                    Toggle("空闲收起态常驻迷你 AI 电量环", isOn: $showIdleMiniRings)

                    HStack {
                        if let last = manager.lastUpdated {
                            Text("上次更新：\(last.formatted(date: .omitted, time: .standard))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("尚未刷新")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("打开统计大窗") {
                            AiUsageStatisticsWindowController.shared.showWindow()
                        }
                        Button(manager.isRefreshing ? "刷新中…" : "立即刷新全部") {
                            Task { await manager.refreshNow(force: true) }
                        }
                        .disabled(manager.isRefreshing)
                    }
                } header: {
                    Text("显示与预警")
                }

                Section {
                    Toggle("启用屏幕贴边 AI HUD（独立悬浮条）", isOn: $edgeHudEnabled)
                    Text("将鼠标移到屏幕边缘即可查看额度、消耗趋势和 Agent 审批提醒。悬浮栏最多展示 12 项，完整列表可在 AI 额度页查看。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if edgeHudEnabled {
                        Picker("平时停靠形态", selection: $edgeHudStyle) {
                            ForEach(AiEdgeHudDisplayStyle.allCases) { style in
                                Text(style.title).tag(style.rawValue)
                            }
                        }

                        Picker("停靠屏幕边缘", selection: $edgeHudSide) {
                            ForEach(AiEdgeHudDockSide.allCases) { side in
                                Text(side.title).tag(side.rawValue)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("悬浮 HUD 尺寸")
                                .font(.callout.weight(.medium))
                            HStack(spacing: 10) {
                                ForEach(AiEdgeHudSizePreset.allCases) { preset in
                                    let ringSize: CGFloat = preset == .standard ? 16 : (preset == .large ? 20 : 24)
                                    let scaleLabel = String(format: "%.2f×", preset.scaleFactor)
                                    SettingsVisualOptionCard(
                                        title: preset.displayName,
                                        subtitle: scaleLabel,
                                        isSelected: edgeHudSize == preset,
                                        action: {
                                            withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                                edgeHudSize = preset
                                            }
                                        }
                                    ) {
                                        ZStack {
                                            Color(red: 0.06, green: 0.07, blue: 0.10)
                                            HStack(spacing: 6) {
                                                ForEach(0..<3, id: \.self) { idx in
                                                    Circle()
                                                        .stroke(idx == 0 ? Color.green : (idx == 1 ? Color.cyan : Color.orange), lineWidth: 2)
                                                        .frame(width: ringSize, height: ringSize)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)

                        Toggle("图标列优先显示百分比 / 余额数字", isOn: $edgeHudShowPercent)
                        Toggle("贴边同步显示 AI Agent 实时动态与审批卡片", isOn: $edgeHudShowAgents)
                        Toggle("全屏应用 / 视频时自动隐藏贴边 HUD", isOn: $edgeHudHideInFullscreen)
                    }
                } header: {
                    Text("屏幕贴边 AI HUD")
                }

                Section {
                    ForEach(manager.providerConfigs) { cfg in
                        if let provider = AiQuotaProviderId(rawValue: cfg.providerId) {
                            providerConfigRow(cfg: cfg, provider: provider)
                        }
                    }
                } header: {
                    Text("AI 平台与账号排序")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("AI 额度")
        .sheet(isPresented: $showGeminiLoginSheet) {
            GeminiWebLoginSheet { cookieHeader in
                draftKeys[AiQuotaProviderId.geminiWeb.rawValue] = cookieHeader
                manager.setApiKey(cookieHeader, for: AiQuotaProviderId.geminiWeb.rawValue)
                Task { await manager.testSingleProvider(AiQuotaProviderId.geminiWeb.rawValue) }
            }
        }
        .onAppear {
            for p in AiQuotaProviderId.allCases where p.requiresApiKey || p.supportsOptionalCookie || p.supportsOptionalToken {
                draftKeys[p.rawValue] = manager.getApiKey(for: p.rawValue)
            }
            for cfg in manager.providerConfigs {
                draftBaseUrls[cfg.providerId] = cfg.baseUrl ?? ""
            }
        }
    }

    @ViewBuilder
    private func providerConfigRow(cfg: AiQuotaProviderConfig, provider: AiQuotaProviderId) -> some View {
        let index = manager.providerConfigs.firstIndex(where: { $0.providerId == cfg.providerId }) ?? 0
        let totalCount = manager.providerConfigs.count
        let feedback = manager.lastTestFeedback[cfg.providerId]

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AiProviderIconView(provider: provider, size: 16)
                    .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(provider.displayName)
                            .font(.headline)
                        Text(provider.categoryLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Text(provider.setupHint)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        manager.moveProvider(cfg.providerId, delta: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .disabled(index == 0)

                    Button {
                        manager.moveProvider(cfg.providerId, delta: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .disabled(index >= totalCount - 1)
                }

                Toggle("", isOn: Binding(
                    get: { cfg.enabled },
                    set: { manager.setProviderEnabled(cfg.providerId, enabled: $0) }
                ))
                .labelsHidden()
            }

            if provider.supportsMultiAccount {
                multiAccountBox(for: provider)
            }

            if provider.supportsWebLogin {
                geminiWebLoginBox
            }

            if provider.requiresBaseUrl {
                HStack(spacing: 8) {
                    TextField("", text: Binding(
                        get: { draftBaseUrls[cfg.providerId] ?? cfg.baseUrl ?? "" },
                        set: { draftBaseUrls[cfg.providerId] = $0 }
                    ), prompt: Text("中转站 Base URL（如 https://api.example.com）"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    Button("保存地址") {
                        manager.setProviderBaseUrl(cfg.providerId, baseUrl: draftBaseUrls[cfg.providerId] ?? "")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()
                }
            }

            let showsKeyInput = provider.requiresApiKey || provider.supportsOptionalToken || (provider.supportsOptionalCookie && !provider.supportsWebLogin)
            let showsOptionsRow = provider.supportsRegion || provider.isBalanceBased

            if showsKeyInput {
                let placeholder: String = {
                    if provider == .cursor {
                        return "可选：留空自动读取本机 Cursor，或粘贴 Cookie"
                    } else if provider == .copilot {
                        return "可选：留空自动读取本机 Copilot / gh，或粘贴 GitHub Token"
                    } else if provider == .qwen {
                        return "粘贴阿里云百炼 API Key（留空自动读取 Qwen CLI）"
                    }
                    return "粘贴 \(provider.displayName) API Key"
                }()
                HStack(spacing: 8) {
                    SecureField("", text: Binding(
                        get: { draftKeys[cfg.providerId] ?? "" },
                        set: { draftKeys[cfg.providerId] = $0 }
                    ), prompt: Text(placeholder))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    Button("保存") {
                        if provider.requiresBaseUrl {
                            manager.setProviderBaseUrl(cfg.providerId, baseUrl: draftBaseUrls[cfg.providerId] ?? "")
                        }
                        manager.setApiKey(draftKeys[cfg.providerId] ?? "", for: cfg.providerId)
                        Task { await manager.testSingleProvider(cfg.providerId) }
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()

                    if !showsOptionsRow {
                        testConnectionButton(cfg: cfg, provider: provider)
                    }
                }
            }

            if showsOptionsRow || !showsKeyInput {
                let regionControl = HStack(spacing: 6) {
                    Text("区域")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Picker("", selection: Binding(
                        get: { cfg.region },
                        set: { manager.setProviderRegion(cfg.providerId, region: $0) }
                    )) {
                        Text("中国大陆 (.cn)").tag("cn")
                        Text("国际版 (Global)").tag("global")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                let budgetControl = HStack(spacing: 6) {
                    Text("满环参考")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    TextField("", value: Binding(
                        get: { cfg.budgetReference },
                        set: { manager.setProviderBudget(cfg.providerId, budget: $0) }
                    ), format: .number, prompt: Text("100"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        if provider.supportsRegion { regionControl }
                        if provider.isBalanceBased { budgetControl }
                        Spacer(minLength: 8)
                        testConnectionButton(cfg: cfg, provider: provider)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        if provider.supportsRegion { regionControl }
                        HStack(spacing: 10) {
                            if provider.isBalanceBased { budgetControl }
                            Spacer(minLength: 8)
                            testConnectionButton(cfg: cfg, provider: provider)
                        }
                    }
                }
            }
            if let fb = feedback {
                Text(fb)
                    .font(.caption)
                    .foregroundStyle(fb.contains("成功") || fb.contains("已添加") ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func testConnectionButton(cfg: AiQuotaProviderConfig, provider: AiQuotaProviderId) -> some View {
        Button("测试连接") {
            if provider.requiresBaseUrl {
                manager.setProviderBaseUrl(cfg.providerId, baseUrl: draftBaseUrls[cfg.providerId] ?? "")
            }
            if provider.requiresApiKey || provider.supportsOptionalToken || (provider.supportsOptionalCookie && !provider.supportsWebLogin) {
                manager.setApiKey(draftKeys[cfg.providerId] ?? "", for: cfg.providerId)
            }
            Task { await manager.testSingleProvider(cfg.providerId) }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder
    private func multiAccountBox(for provider: AiQuotaProviderId) -> some View {
        let pid = provider.rawValue
        let accounts = manager.accounts(for: pid)
        let isBusy = (pid == "antigravity" && manager.isLoggingInAntigravity) || (manager.loggingInProviderId == pid)

        VStack(alignment: .leading, spacing: 6) {
            if !accounts.isEmpty {
                ForEach(Array(accounts.enumerated()), id: \.element.id) { index, acct in
                    HStack(spacing: 8) {
                        Text("\(index + 1)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 15, height: 15)
                            .background(Circle().fill(provider.brandColor.opacity(0.85)))
                        let displayLabel = acct.label.trimmingCharacters(in: .whitespacesAndNewlines)
                        let shownName = displayLabel.isEmpty ? acct.email : displayLabel
                        Text(shownName)
                            .truncationMode(.middle)
                            .help(acct.email)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        let rowKey = "\(pid):\(acct.id)"
                        Button("改名") {
                            renameDraft = shownName
                            renamingAccountKey = rowKey
                        }
                        .fixedSize()
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .popover(isPresented: Binding(
                            get: { renamingAccountKey == rowKey },
                            set: { if !$0 && renamingAccountKey == rowKey { renamingAccountKey = nil } }
                        )) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("重命名账号备注")
                                    .font(.caption.weight(.semibold))
                                TextField("留空恢复原邮箱", text: $renameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 210)
                                    .onSubmit {
                                        manager.renameAccount(providerId: pid, accountId: acct.id, newLabel: renameDraft)
                                        renamingAccountKey = nil
                                    }
                                HStack {
                                    Spacer()
                                    Button("取消") { renamingAccountKey = nil }
                                    Button("保存") {
                                        manager.renameAccount(providerId: pid, accountId: acct.id, newLabel: renameDraft)
                                        renamingAccountKey = nil
                                    }
                                    .keyboardShortcut(.defaultAction)
                                }
                            }
                            .padding(12)
                        }
                        if accounts.count > 1 {
                            HStack(spacing: 2) {
                                Button {
                                    manager.moveAccount(providerId: pid, accountId: acct.id, delta: -1)
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 20, height: 20)
                                }
                                .buttonStyle(.borderless)
                                .disabled(index == 0)
                                .help("上移账号顺序（同步灵动岛、贴边 HUD 与桌面小组件）")

                                Button {
                                    manager.moveAccount(providerId: pid, accountId: acct.id, delta: 1)
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 20, height: 20)
                                }
                                .buttonStyle(.borderless)
                                .disabled(index == accounts.count - 1)
                                .help("下移账号顺序（同步灵动岛、贴边 HUD 与桌面小组件）")
                            }
                        }
                        Button("移除") {
                            manager.removeAccount(providerId: pid, accountId: acct.id)
                        }.fixedSize()
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                }
            }

            HStack(spacing: 8) {
                if provider.supportsBrowserOAuthLogin {
                    Button {
                        Task { await manager.addAccountViaOAuth(providerId: pid) }
                    } label: {
                        Label(
                            isBusy ? "等待浏览器授权…" : "登录添加账号",
                            systemImage: "plus.circle.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                if provider.supportsCodePasteOAuthLogin {
                    Button {
                        if let sess = manager.beginClaudeOAuthPKCE() {
                            claudeOAuthSession = sess
                            claudeAuthCodeDraft = ""
                            claudeAccountLabelDraft = ""
                        }
                    } label: {
                        Label(
                            isBusy ? "正在验证授权…" : "浏览器登录添加",
                            systemImage: "plus.circle.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                if provider.supportsLocalAccountImport {
                    Button {
                        Task { await manager.importLocalAccount(providerId: pid) }
                    } label: {
                        Label("导入本机账号", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                if provider.supportsManualAccountAdd {
                    Button {
                        if manualAccountExpandedProvider == pid {
                            manualAccountExpandedProvider = nil
                        } else {
                            manualAccountExpandedProvider = pid
                            manualAccountLabelDraft = ""
                            manualAccountCredDraft = ""
                        }
                    } label: {
                        Label(
                            manualAccountExpandedProvider == pid ? "收起手动添加" : "凭据添加",
                            systemImage: "key.fill"
                        )
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            if provider == .claude, let sess = claudeOAuthSession {
                VStack(alignment: .leading, spacing: 6) {
                    Text("在浏览器完成 Claude 登录后，复制页面上的授权码粘贴到下方：")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("", text: $claudeAccountLabelDraft, prompt: Text("账号备注（可选，如 work）"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        TextField("", text: $claudeAuthCodeDraft, prompt: Text("粘贴 Claude 页面返回的授权码（code#state）"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                        Button("确认绑定") {
                            let code = claudeAuthCodeDraft
                            let lbl = claudeAccountLabelDraft
                            Task {
                                let ok = await manager.completeClaudeOAuthPKCE(
                                    code: code,
                                    verifier: sess.verifier,
                                    state: sess.state,
                                    customLabel: lbl
                                )
                                if ok {
                                    claudeOAuthSession = nil
                                    claudeAuthCodeDraft = ""
                                    claudeAccountLabelDraft = ""
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(claudeAuthCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                        Button("取消") {
                            claudeOAuthSession = nil
                            claudeAuthCodeDraft = ""
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(provider.brandColor.opacity(0.08))
                )
            }

            if manualAccountExpandedProvider == pid {
                let credPlaceholder: String = {
                    switch provider {
                    case .copilot: return "粘贴 GitHub Token（gho_ / ghp_）"
                    case .cursor: return "粘贴 Cursor Cookie 或 WorkosCursorSessionToken"
                    case .codex: return "粘贴 auth.json 全文"
                    case .claude: return "粘贴 Claude OAuth Token 或 .credentials.json"
                    default: return "粘贴账号凭据"
                    }
                }()
                HStack(spacing: 6) {
                    TextField("", text: $manualAccountLabelDraft, prompt: Text("账号名 / 备注"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                    SecureField("", text: $manualAccountCredDraft, prompt: Text(credPlaceholder))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    Button("添加") {
                        let lbl = manualAccountLabelDraft
                        let cred = manualAccountCredDraft
                        manualAccountExpandedProvider = nil
                        manualAccountLabelDraft = ""
                        manualAccountCredDraft = ""
                        Task {
                            await manager.addManualAccount(providerId: pid, label: lbl, credential: cred)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(manualAccountCredDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.08))
                )
            }
        }
        .padding(.vertical, 2)
    }

    private var geminiWebLoginBox: some View {
        let savedCookie = manager.getApiKey(for: AiQuotaProviderId.geminiWeb.rawValue)
        let isLoggedIn = !savedCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    showGeminiLoginSheet = true
                } label: {
                    Label(
                        isLoggedIn ? "重新登录 Google 账号" : "一键登录 Google 账号",
                        systemImage: "person.badge.key.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if isLoggedIn {
                    Label("已保存登录态", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)

                    Spacer()

                    Button("退出登录") {
                        draftKeys[AiQuotaProviderId.geminiWeb.rawValue] = ""
                        manager.setApiKey("", for: AiQuotaProviderId.geminiWeb.rawValue)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.red)
                }
            }

            DisclosureGroup("手动粘贴 Cookie（可选）", isExpanded: $showManualCookieBox) {
                HStack(spacing: 8) {
                    SecureField("", text: Binding(
                        get: { draftKeys[AiQuotaProviderId.geminiWeb.rawValue] ?? "" },
                        set: { draftKeys[AiQuotaProviderId.geminiWeb.rawValue] = $0 }
                    ), prompt: Text("粘贴 gemini.google.com 的 Cookie 请求头"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    Button("保存") {
                        manager.setApiKey(draftKeys[AiQuotaProviderId.geminiWeb.rawValue] ?? "", for: AiQuotaProviderId.geminiWeb.rawValue)
                        Task { await manager.testSingleProvider(AiQuotaProviderId.geminiWeb.rawValue) }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

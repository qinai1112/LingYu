import SwiftUI
import AppKit

struct DownloadArea: View {
    @ObservedObject private var downloads = DownloadCenter.shared
    @ObservedObject private var chains = FileChains.shared
    @ObservedObject private var transfer = QuickTransferManager.shared
    @State private var info = ""
    @State private var templateName = ""
    @State private var scrolledDownloadId: UUID? = nil

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Picker("文件",selection:$chains.tab) {
                Text("下载中心").tag(0)
                Text("文件操作链").tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            if chains.tab == 0 { downloadList } else { editor }
        }.padding(18).frame(minWidth:450,minHeight:330).background(Color.black.opacity(0.8))
    }

    private var downloadList: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Toggle("监听下载目录",isOn:$downloads.enabled)
                Toggle("胶囊提醒",isOn:$downloads.notify)
                Spacer()
                ActionFeedbackHistoryButton()
                Menu("管理") {
                    Button("选择监听目录…") { downloads.choose() }
                    Button("恢复系统下载目录") { downloads.choose(true) }
                    Button("忽略本批提醒") { downloads.mute() }
                    Button("清除已结束记录（保留文件）") { downloads.prune(clear:true) }
                }.fixedSize()
            }
            Text(downloads.status + " · 识别浏览器临时文件与 GitHub 拉包").font(.caption).foregroundStyle(.secondary)
            if !info.isEmpty { Text(info).foregroundStyle(.mint) }
            if downloads.items.isEmpty {
                ContentUnavailableView("暂无下载", systemImage:"arrow.down.circle", description:Text("只记录新任务，视频和音乐缓冲不会触发下载提示。"))
            } else {
                let ordered = downloads.items.sorted { $0.running && !$1.running }
                ScrollView(.vertical) {
                    LazyVStack(spacing: 6) {
                        ForEach(ordered) { item in
                            HStack {
                                Image(systemName:item.ready ? "checkmark.circle.fill" : "arrow.down.circle").foregroundStyle(.cyan)
                                VStack(alignment:.leading) {
                                    Text(DownloadMatch.target(item.url)?.lastPathComponent ?? item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Text(item.detail).font(.caption).foregroundStyle(.secondary)
                                    if let p = item.progress { ProgressView(value:p) }
                                }
                                Spacer()
                                if item.ready && !FileManager.default.fileExists(atPath:item.url.path) {
                                    Text("文件已移动").font(.caption)
                                } else if item.ready {
                                    if item.url.pathExtension.lowercased() == "zip" {
                                        Button("预览") { ArchivePreviewManager.shared.openPreview(archivePath:item.url.path) }
                                    }
                                    Button("定位") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                                    Button("暂存") {
                                        do { try chains.shelve(item.url); info = "已加入暂存架" }
                                        catch { info = error.localizedDescription }
                                    }
                                    Button("处理") { chains.select([item.url]) }.tint(.cyan).onDrag { NSItemProvider(object:item.url as NSURL) }
                                } else if let retry = item.retry { Button("重试",action:retry) }
                                else if item.owned && item.running { Button("取消") { downloads.cancel(item.id) } }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                            .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollPosition(id: $scrolledDownloadId)
                .onChange(of: scrolledDownloadId) { _, newId in
                    if let newId {
                        NotchInteractionCoordinator.shared.rememberScrollItem(newId.uuidString, forPage: "downloads")
                    }
                }
                .onAppear {
                    if scrolledDownloadId == nil,
                       let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "downloads"),
                       let uid = UUID(uuidString: saved),
                       downloads.items.contains(where: { $0.id == uid }) {
                        scrolledDownloadId = uid
                    }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var editor: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Button("选择文件…") {
                    let picker = NSOpenPanel(); picker.allowsMultipleSelection = true
                    if picker.runModal() == .OK { chains.select(picker.urls) }
                }
                Text(chains.inputs.first?.lastPathComponent ?? "也可从暂存架或截图右键菜单添加")
                    .truncationMode(.middle).lineLimit(1)
                if !chains.inputs.isEmpty {
                    Menu("\(chains.inputs.count) 项") {
                        ForEach(chains.inputs.indices,id:\.self) { i in
                            Button(chains.inputs[i].lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([chains.inputs[i]]) }
                        }
                    }.fixedSize()
                }
            }
            Picker("模板",selection:Binding(get:{chains.recipe},set:{chains.choose($0)})) {
                ForEach(ChainRecipe.allCases) { r in Text(r.rawValue).tag(r).disabled(!r.accepts(chains.inputs)) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Menu("我的模板") {
                    if chains.saved.isEmpty { Text("尚无个人模板") }
                    ForEach(chains.saved) { preset in
                        Button(preset.name) { chains.apply(preset) }.disabled(!preset.recipe.accepts(chains.inputs))
                    }
                    if !chains.saved.isEmpty {
                        Menu("移除模板") {
                            ForEach(chains.saved) { preset in
                                Button(preset.name) {
                                    chains.saved.removeAll { $0.id == preset.id }
                                    chains.persist()
                                }
                            }
                        }
                    }
                }.fixedSize()
                if chains.recipe != .send {
                    TextField("模板名称",text:$templateName).textFieldStyle(.roundedBorder).onChange(of:templateName) { _, name in templateName = String(name.prefix(32)) }
                    Button(chains.saved.contains(where:{ $0.name == templateName.trimmingCharacters(in:.whitespacesAndNewlines) }) ? "更新模板" : "存为模板") {
                        chains.store(name:templateName); templateName = ""
                    }.disabled(templateName.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
            }
            if chains.recipe == .send { Text(chains.recipe.steps).foregroundStyle(.cyan) }
            else {
                Toggle(chains.recipe == .pdf ? "压缩后加入暂存架" : (chains.recipe == .share ? "压缩后复制图片并替换剪贴板" : "打包前按 图片_001 顺序重命名"),isOn:$chains.followUp)
            }
            if chains.recipe == .send {
                HStack {
                    Button("刷新附近设备") { transfer.probePeers() }
                    Menu("选择已配对设备") {
                        ForEach(transfer.peers.filter { transfer.isPeerTrusted($0) }) { peer in
                            Button(peer.deviceName) { confirm(peer) }
                        }
                    }.disabled(chains.inputs.isEmpty || !transfer.peers.contains(where: { transfer.isPeerTrusted($0) }))
                }
            } else {
                HStack {
                    Picker("参数",selection:$chains.option) {
                        ForEach(chains.recipe.choices.indices,id:\.self) { i in Text(chains.recipe.choices[i]).tag(i) }
                    }.frame(maxWidth:155)
                    Button("保存为默认参数") {
                        UserDefaults.standard.set(chains.option,forKey:"chain."+chains.recipe.rawValue)
                        chains.notice = "已保存「\(chains.recipe.rawValue)」参数"
                    }
                    Spacer()
                    Button("加入队列") {
                        chains.enqueue(ChainJob(files:chains.inputs,recipe:chains.recipe,option:chains.option,followUp:chains.followUp))
                    }.buttonStyle(.borderedProminent).disabled(!chains.recipe.accepts(chains.inputs))
                }
                Text(chains.recipe == .pdf ? "输出 *_压缩.pdf · 保留原件" : (chains.recipe == .share ? "移除 EXIF · 输出 *_分享 · 保留原件" : "输出 ZIP · 保留原件")).font(.caption)
            }
            if !chains.notice.isEmpty { Text(chains.notice).foregroundStyle(.mint) }
            List(chains.history) { job in
                HStack {
                    VStack(alignment:.leading) {
                        Text(job.recipe.rawValue+" · "+(job.files.first?.lastPathComponent ?? "")).lineLimit(1)
                        Text(job.message).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !job.finished { Button("取消") { chains.stop(job) } }
                    if job.canRetry { Button("重试") { chains.enqueue(ChainJob(files:job.files,recipe:job.recipe,option:job.option,followUp:job.followUp)) } }
                    if let url = job.output {
                        Button("定位") { SmartFileManager.shared.revealOutput(url.path) }
                            .onDrag { NSItemProvider(object:(job.accessibleOutput ?? url) as NSURL) }
                        if url.pathExtension.lowercased() == "zip" {
                            Button("预览") { ArchivePreviewManager.shared.openPreview(archivePath:url.path) }
                        }
                        Button("继续处理") { chains.select([job.accessibleOutput ?? url]) }
                    }
                }
            }.buttonStyle(.bordered)
        }
    }

    private func confirm(_ peer: QuickTransferPeer) {
        let files = chains.inputs
        let alert = NSAlert()
        alert.messageText = "向 \(peer.deviceName) 发送 \(files.count) 个文件？"
        let size = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
        alert.informativeText = ByteCountFormatter.string(fromByteCount:Int64(size),countStyle:.file) + " · " + files.prefix(8).map(\.lastPathComponent).joined(separator:"、") + (files.count > 8 ? " 等" : "")
        alert.addButton(withTitle:"发送"); alert.addButton(withTitle:"取消")
        guard alert.runModal() == .alertFirstButtonReturn, transfer.isPeerTrusted(peer) else { return }
        transfer.sendFiles(files,to:peer)
        chains.notice = "已交给快传 · \(peer.deviceName)"
    }
}

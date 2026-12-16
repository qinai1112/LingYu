import SwiftUI
import AppKit

enum ChainRecipe: String, CaseIterable, Identifiable, Codable {
    case pdf = "论文瘦身", share = "截图分享", batch = "批量整理", send = "双端交付"
    var id: String { rawValue }
    var choices: [String] {
        switch self {
        case .pdf: return ["轻度","均衡","极限"]
        case .share: return ["1 MB","2 MB","5 MB"]
        case .batch: return ["1280 px","1920 px","2560 px"]
        case .send: return []
        }
    }
    var steps: String {
        switch self {
        case .pdf: return "压缩 PDF → 生成副本 → 加入暂存架"
        case .share: return "移除 EXIF → 尝试压至目标体积 → 复制结果图片"
        case .batch: return "限制长边 → 图片_001 顺序命名 → 打包 ZIP"
        case .send: return "核对文件 → 选择已配对设备 → 确认发送"
        }
    }
    func accepts(_ files: [URL]) -> Bool {
        guard !files.isEmpty else { return false }
        let images = files.allSatisfy { ["jpg","jpeg","png"].contains($0.pathExtension.lowercased()) }
        switch self {
        case .pdf: return files.count == 1 && files[0].pathExtension.lowercased() == "pdf"
        case .share: return files.count == 1 && images
        case .batch: return images
        case .send: return true
        }
    }
}

struct SavedChain: Codable, Identifiable {
    let id: UUID
    let name: String
    let recipe: ChainRecipe
    let option: Int
    let followUp: Bool
}

struct ChainJob: Identifiable {
    let id = UUID()
    let files: [URL]
    let recipe: ChainRecipe
    let option: Int
    var followUp = true
    var message = "等待执行"
    var output: URL?
    var accessibleOutput: URL?
    var canRetry = false
    var finished = false
}

@MainActor
final class FileChains: ObservableObject {
    static let shared = FileChains()
    @Published var tab = 0
    @Published var inputs = [URL]()
    @Published var recipe = ChainRecipe.pdf
    @Published var option = 1
    @Published var followUp = true
    @Published var saved = (try? JSONDecoder().decode([SavedChain].self, from: UserDefaults.standard.data(forKey:"lySavedChains") ?? Data()))?.filter { $0.recipe != .send && (0...2).contains($0.option) } ?? []
    @Published var history = [ChainJob]()
    func store(name: String) {
        let title = String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(32))
        guard !title.isEmpty, recipe != .send else { return }
        saved.removeAll { $0.name == title }
        saved.insert(SavedChain(id:UUID(),name:title,recipe:recipe,option:option,followUp:followUp),at:0)
        persist()
        notice = "已保存模板「\(title)」"
    }
    func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(saved),forKey:"lySavedChains")
    }
    func apply(_ item: SavedChain) {
        recipe = item.recipe; option = item.option; followUp = item.followUp
        notice = "已应用「\(item.name)」"
    }
    @Published var notice = ""
    private var running: UUID?
    private var smart: SmartFileManager?
    private var cancelRequested = false

    func select(_ urls: [URL]) {
        inputs = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
        choose(ChainRecipe.allCases.first { $0.accepts(inputs) } ?? .pdf)
        tab = 1
        notice = ""
    }
    func choose(_ value: ChainRecipe) {
        recipe = value; followUp = true
        let saved = UserDefaults.standard.object(forKey: "chain."+recipe.rawValue) as? Int
        option = min(2,max(0,saved ?? (recipe == .share ? 0 : 1)))
    }
    func enqueue(_ job: ChainJob) {
        guard !history.contains(where: { !$0.finished && $0.files == job.files && $0.recipe == job.recipe && $0.option == job.option && $0.followUp == job.followUp }) else {
            notice = "相同任务已在队列中"; return
        }
        notice = ""
        history.insert(job, at: 0)
        if history.count > 30, history.last?.finished == true { history.removeLast() }
        advance()
    }
    func stop(_ job: ChainJob) {
        if running == job.id {
            cancelRequested = true; smart?.cancelJob()
            update(job.id, "正在停止 · 已开始的 PDF 仅保留副本")
        } else { history.removeAll { $0.id == job.id } }
    }

    private func update(_ id: UUID, _ text: String) {
        if let index = history.firstIndex(where: { $0.id == id }), history[index].message != text {
            history[index].message = text
        }
    }

    func shelve(_ url: URL, temporary: Bool = false) throws {
        let mark = try Bookmark(url: url)
        ShelfStateViewModel.shared.add([ShelfItem(kind: .file(bookmark: mark.data), isTemporary: temporary)])
    }
    private func advance() {
        guard running == nil, let job = history.last(where: { !$0.finished }) else { return }
        running = job.id; cancelRequested = false
        Task {
            defer {
                ActionFeedbackCenter.shared.dismissProgress(id: "chain.\(job.id.uuidString)")
                smart = nil
                running = nil
                if let i = history.firstIndex(where: { $0.id == job.id }) { history[i].finished = true }
                advance()
            }
            let scoped = job.files.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            do {
                guard job.recipe.accepts(job.files), job.files.allSatisfy({ FileManager.default.isReadableFile(atPath:$0.path) }) else {
                    throw CocoaError(.fileReadNoPermission)
                }
                while SmartFileManager.shared.isBusy || PdfToolboxManager.shared.isBusy {
                    if cancelRequested { throw CancellationError() }
                    try await Task.sleep(for: .milliseconds(350))
                }
                if cancelRequested { throw CancellationError() }
                let output: URL
                var summary: String
                if job.recipe == .pdf {
                    let pdf = PdfToolboxManager()
                    pdf.inputURLs = job.files
                    pdf.compressLevel = [PdfCompressLevel.light, .balanced, .extreme][job.option]
                    pdf.runCompress()
                    while pdf.isBusy {
                        if !cancelRequested {
                            update(job.id,pdf.stageText)
                            ActionFeedbackCenter.shared.reportProgress(
                                id: "chain.\(job.id.uuidString)",
                                title: "\(job.recipe.rawValue)：\(pdf.stageText)",
                                progress: nil
                            )
                        }
                        try await Task.sleep(for:.milliseconds(260))
                    }
                    switch pdf.phase {
                    case .completed(let path, let info): output = URL(fileURLWithPath:path); summary = info
                    case .failed(let why): throw NSError(domain:"PDF",code:1,userInfo:[NSLocalizedDescriptionKey:why])
                    default: throw CancellationError()
                    }
                } else {
                    let image = SmartFileManager()
                    smart = image; image.inputURLs = job.files
                    image.renameEnabled = job.recipe != .batch || job.followUp
                    if job.recipe == .batch {
                        image.targetSizePreset = .unlimited
                        image.resizeMode = .maxEdge
                        image.resizeMaxEdge = [1280,1920,2560][job.option]
                        image.renameTemplate = "图片_{001}"
                        image.packageAsZip = true
                    } else {
                        image.renameSuffix = "_分享"
                        image.targetSizePreset = [SmartTargetSizePreset.mb1,.mb2,.mb5][job.option]
                    }
                    image.runProcess()
                    while image.isBusy {
                        if !cancelRequested {
                            update(job.id,image.stageText)
                            ActionFeedbackCenter.shared.reportProgress(
                                id: "chain.\(job.id.uuidString)",
                                title: "\(job.recipe.rawValue)：\(image.stageText)",
                                progress: nil
                            )
                        }
                        try await Task.sleep(for:.milliseconds(260))
                    }
                    switch image.phase {
                    case .completed(let path, _, let info): output = URL(fileURLWithPath:path); summary = info
                    case .failed(let why): throw NSError(domain:"Image",code:1,userInfo:[NSLocalizedDescriptionKey:why])
                    default: throw CancellationError()
                    }
                }
                guard let i = history.firstIndex(where: { $0.id == job.id }) else { return }
                history[i].output = output
                if cancelRequested { update(job.id,"已停止后续操作，已生成副本"); return }
                var readable = output
                if !FileManager.default.isReadableFile(atPath:output.path) {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LingYuChainDrag",isDirectory:true)
                    guard let path = await XPCHelperClient.shared.prepareArchiveDragPath(sourcePath:output.path,destDir:dir.path) else {
                        update(job.id,"副本已生成，请在访达中查看"); return
                    }
                    readable = URL(fileURLWithPath:path)
                }
                if let index = history.firstIndex(where: { $0.id == job.id }) { history[index].accessibleOutput = readable }
                if cancelRequested { update(job.id,"已停止后续操作，已生成副本"); return }
                if job.recipe == .pdf && job.followUp {
                    if readable != output {
                        guard let copy = await Task.detached(priority:.utility,operation: { [readable] in
                            TemporaryFileStorageService.shared.copyItemToTempSync(from:readable)
                        }).value else { throw CocoaError(.fileWriteUnknown) }
                        try shelve(copy, temporary:true)
                    } else { try shelve(output) }
                    summary += " · 已加入暂存架"
                }
                if job.recipe == .share && job.followUp {
                    guard let image = NSImage(contentsOf:readable), image.isValid else { throw CocoaError(.fileReadCorruptFile) }
                    let bytes = (try? readable.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if bytes > [1,2,5][job.option]*1048576 { summary += " · 未达目标" }
                    NSPasteboard.general.clearContents()
                    summary += NSPasteboard.general.writeObjects([image]) ? " · 已复制" : " · 复制失败"
                }
                update(job.id,summary)
                ActionFeedbackCenter.shared.reportSuccess(
                    id: "chain.\(job.id.uuidString)",
                    title: "\(job.recipe.rawValue)完成",
                    detail: summary,
                    primaryAction: ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看处理结果") {
                        NSWorkspace.shared.activateFileViewerSelecting([output])
                    }
                )
            } catch {
                if let i = history.firstIndex(where: { $0.id == job.id }) {
                    history[i].canRetry = history[i].output == nil
                    let msg = error is CancellationError ? "已取消" : error.localizedDescription
                    update(job.id, msg)
                    if !(error is CancellationError) {
                        let retryAction: ActionFeedbackAction? = history[i].canRetry ? ActionFeedbackAction(label: "重试", accessibilityLabel: "重试文件操作链") { [weak self] in
                            self?.enqueue(ChainJob(files: job.files, recipe: job.recipe, option: job.option, followUp: job.followUp))
                        } : nil
                        ActionFeedbackCenter.shared.reportError(
                            id: "chain.\(job.id.uuidString)",
                            title: "\(job.recipe.rawValue)失败",
                            detail: msg,
                            retryAction: retryAction
                        )
                    }
                }
            }
        }
    }
}

@MainActor
enum FileWorkspace {
    private static var window: NSWindow?
    static func show(_ files: [URL]? = nil) {
        if let files { FileChains.shared.select(files) } else { FileChains.shared.tab = 0 }
        DownloadCenter.shared.prune()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x:0,y:0,width:590,height:465), styleMask:[.titled,.closable,.miniaturizable,.resizable], backing:.buffered, defer:false)
            w.title = "灵屿 · 文件"; w.minSize = NSSize(width:480,height:380)
            w.contentView = NSHostingView(rootView: DownloadArea().preferredColorScheme(.dark))
            w.isReleasedWhenClosed = false; w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }
}

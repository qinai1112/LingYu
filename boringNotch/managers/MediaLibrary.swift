import AppKit
import SwiftUI
import ImageIO
import CryptoKit
import CoreImage
import Vision

@MainActor
final class MediaThumbCache {
    private let limit: Int
    private var entries: [URL: (NSImage, Int, Date?, Int?)] = [:]
    private var order = [URL]()
    private(set) var bytes = 0
    var count: Int { entries.count }
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning,.critical],queue: .main)
    init(megabytes: Int) {
        limit = megabytes * 1048576
        pressure.setEventHandler { [weak self] in self?.removeAll() }
        pressure.resume()
    }
    deinit { pressure.cancel() }
    subscript(key: URL) -> NSImage? {
        get {
            guard let hit = entries[key] else { return nil }
            let info = try? URL(fileURLWithPath: key.path).resourceValues(forKeys: [.contentModificationDateKey,.fileSizeKey])
            guard hit.2 == info?.contentModificationDate && hit.3 == info?.fileSize else {
                removeValue(forKey: key)
                return nil
            }
            order.removeAll { $0 == key }; order.append(key)
            return hit.0
        }
        set {
            removeValue(forKey: key)
            guard let image = newValue else { return }
            let cost = image.representations.reduce(0) { $0 + max(1,$1.pixelsWide) * max(1,$1.pixelsHigh) * 4 }
            guard cost > 0, cost <= limit else { return }
            while bytes + cost > limit, let first = order.first { removeValue(forKey:first) }
            let info = try? URL(fileURLWithPath: key.path).resourceValues(forKeys: [.contentModificationDateKey,.fileSizeKey])
            entries[key] = (image,cost,info?.contentModificationDate,info?.fileSize); bytes += cost; order.append(key)
        }
    }
    func removeValue(forKey key: URL) {
        if let old = entries.removeValue(forKey:key) { bytes -= old.1 }
        order.removeAll { $0 == key }
    }
    func removeAll() { entries.removeAll(); order.removeAll(); bytes = 0 }
    nonisolated static func preview(_ url: URL, size: Int) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceShouldCacheImmediately:true,
                kCGImageSourceThumbnailMaxPixelSize:size
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage:cg,size:.zero)
    }
}

private struct MaterialFile: Identifiable, Sendable {
    let url: URL
    let date: Date
    let kind: String
    var id: URL { url }
    var isMovie: Bool { kind == "录屏" && url.pathExtension.lowercased() != "gif" }
    var name: String { url.lastPathComponent }
}

extension NSWindow {
    func handleMediaUndo(_ event: NSEvent) -> Bool {
        guard isKeyWindow, attachedSheet == nil, !(firstResponder is NSText),
              event.type == .keyDown, !event.isARepeat,
              event.charactersIgnoringModifiers?.lowercased() == "z",
              event.modifierFlags.intersection([.shift,.control,.command,.option]) == .command else { return false }
        return ActionFeedbackCenter.shared.undoLatest()
    }
}

private final class LibraryWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleMediaUndo(event) || super.performKeyEquivalent(with:event)
    }
}

@MainActor
final class MediaCatalog: NSObject, ObservableObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        scan?.cancel()
        history.removeAll()
        window?.contentView = nil
        notice = ""
    }
    static let shared = MediaCatalog()
    @Published fileprivate var trash = [MaterialFile]()
    @Published fileprivate var notice = ""
    @Published private var favorites = Set(UserDefaults.standard.stringArray(forKey:"media.stars") ?? [])
    @Published fileprivate var tags = UserDefaults.standard.dictionary(forKey:"media.tags") as? [String:String] ?? [:]
    private var window: NSWindow?
    func isFavorite(_ url: URL) -> Bool { favorites.contains(url.path) }
    fileprivate func isFavorite(_ file: MaterialFile) -> Bool {
        let url = file.url
        guard file.kind == "剪贴板" else { return isFavorite(url) }
        let board = ClipboardManager.shared
        return board.items.contains { $0.kind == .image && $0.isPinned && board.imageURL(for: $0) == url }
    }
    fileprivate func star(_ files: [MaterialFile]) {
        let add = !files.allSatisfy { isFavorite($0) }
        for file in files {
            if file.kind == "剪贴板" {
                let board = ClipboardManager.shared
                if let entry = board.items.first(where: { $0.kind == .image && board.imageURL(for:$0) == file.url }), entry.isPinned != add {
                    board.togglePin(entry)
                }
                favorites.remove(file.url.path)
            } else if add { favorites.insert(file.url.path) } else { favorites.remove(file.url.path) }
        }
        UserDefaults.standard.set(Array(favorites),forKey:"media.stars")
    }
    func confirmClear(_ recordings: Bool) {
        let origin = NSApp.currentEvent?.window
        let alert = NSAlert()
        alert.messageText = recordings ? "将未收藏的录屏移入最近删除？" : "将未收藏的截图移入最近删除？"
        alert.informativeText = "收藏的素材将保留。其他文件可在素材库恢复，保留 7 天。"
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"移入最近删除")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        NotchInteractionCoordinator.shared.requestUndoFocus(origin)
        if recordings { ScreenRecorderManager.shared.clearAll() }
        else { ScreenshotManager.shared.clearAll() }
    }

    func show() {
        if window == nil {
            let w = LibraryWindow(contentRect:NSRect(x:0,y:0,width:940,height:624),
                             styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.title = "灵屿 · 素材库"
            w.minSize = NSSize(width:780,height:490)
            w.setFrameAutosaveName("LingYuMediaLibrary")
            w.center()
            window = w
        }
        if window?.isVisible != true {
            window?.contentView = NSHostingView(rootView: MediaLibraryView().preferredColorScheme(.dark))
        }
        reloadTrash()
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }

    private var scan: Task<Void, Never>?
    @Published fileprivate var history = [MaterialFile]()
    func reloadTrash() {
        scan?.cancel()
        let folders = [(ScreenshotManager.shared.screenshotsTrashStagingDirectory,"截图"),
                       (ScreenRecorderManager.shared.recordingsTrashStagingDirectory,"录屏")]
        let sources = [(ScreenshotManager.shared.screenshotsDirectory,"截图",ScreenshotManager.supportedExtensions),
                       (ScreenRecorderManager.shared.recordingsDirectory,"录屏",ScreenRecorderManager.supportedExtensions)]
        let omit = ScreenRecorderManager.shared.activeOutputURL
        let includeHistory = window?.contentView != nil
        scan = Task {
            let result = await Task.detached(priority: .utility) {
                var files = [MaterialFile]()
                if includeHistory {
                    let keys: Set<URLResourceKey> = [.isRegularFileKey,.creationDateKey,.contentModificationDateKey,.isSymbolicLinkKey]
                    for (dir,kind,extensions) in sources {
                        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
                        for url in urls where url != omit && extensions.contains(url.pathExtension.lowercased()) {
                            guard let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true, info.isSymbolicLink != true else { continue }
                            files.append(MaterialFile(url: url, date: info.creationDate ?? info.contentModificationDate ?? .distantPast, kind: kind))
                        }
                    }
                }
                return (files, Self.scanTrash(folders))
            }.value
            guard !Task.isCancelled else { return }
            history = result.0
            trash = result.1
        }
    }

    private nonisolated static func scanTrash(_ directories: [(URL,String)]) -> [MaterialFile] {
        let fm = FileManager.default
        var list = [MaterialFile]()
        for (dir,kind) in directories {
            let folders = (try? fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)) ?? []
            for folder in folders where folder.lastPathComponent.hasPrefix("recent-") {
                let parts = folder.lastPathComponent.split(separator:"-",maxSplits:2)
                guard parts.count == 3, UUID(uuidString:String(parts[2])) != nil,
                      let stamp = Double(parts[1]), stamp.isFinite,
                      (try? folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true,
                      let urls = try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.isRegularFileKey]) else { continue }
                if urls.isEmpty { _ = rmdir(folder.path); continue }
                if Date().timeIntervalSince1970 - stamp > 604800,
                   (try? fm.trashItem(at:folder,resultingItemURL:nil)) != nil { continue }
                for url in urls where (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true {
                    list.append(MaterialFile(url:url,date:Date(timeIntervalSince1970:stamp),kind:kind))
                }
            }
        }
        return list.sorted { $0.date > $1.date }
    }

    fileprivate func restore(_ files: [MaterialFile]) {
        var success = 0
        for file in files {
            let dir = file.kind == "截图" ? ScreenshotManager.shared.screenshotsDirectory : ScreenRecorderManager.shared.recordingsDirectory
            let original = dir.appendingPathComponent(file.name)
            guard let op = SafeFileUndoManager.shared.recordLocalMoveOrRename(label:"恢复",moves:[(original,file.url)]) else { continue }
            let result = SafeFileUndoManager.shared.performUndo(operationId:op.id)
            success += result.restoredCount
            if result.restoredCount > 0 { ActionFeedbackCenter.shared.didRestoreFile(file.url) }
        }
        ScreenshotManager.shared.loadSavedScreenshots()
        ScreenRecorderManager.shared.loadSavedRecordings()
        reloadTrash()
        notice = "已恢复 \(success) 项" + (success < files.count ? "，其余文件请在访达中检查" : "")
    }
}

private struct MediaLibraryView: View {
    @ObservedObject private var catalog = MediaCatalog.shared
    @ObservedObject private var shots = ScreenshotManager.shared
    @ObservedObject private var movies = ScreenRecorderManager.shared
    @ObservedObject private var clipboard = ClipboardManager.shared
    @State private var section = "全部"
    @State private var query = ""
    @State private var selection = [URL]()
    @State private var tag = ""
    @State private var editingTag = false
    @State private var confirming = false
    @State private var comparing = false
    @State private var duplicateURLs = Set<URL>()
    @State private var analysis: Task<Void,Never>?
    @State private var scanning = false
    @State private var ocr = [URL:String]()
    @State private var bytes: Int64 = 0
    private var files: [MaterialFile] {
        if section == "最近删除" { return catalog.trash }
        var list = catalog.history
        list += clipboard.items.compactMap { item in
            guard item.kind == .image, let url = clipboard.imageURL(for:item) else { return nil }
            return MaterialFile(url:url,date:item.createdAt,kind:"剪贴板")
        }
        return list.sorted { $0.date > $1.date }
    }
    private var filtered: [MaterialFile] {
        files.filter { f in
            let matches = section == "全部" || section == "最近删除" || section == f.kind ||
                (section == "收藏" && catalog.isFavorite(f)) || (section == "重复" && duplicateURLs.contains(f.url))
            guard matches, !query.isEmpty else { return matches }
            let text = [f.name,catalog.tags[f.url.path] ?? "",ocr[f.url] ?? "",f.date.formatted()].joined(separator:" ")
            return text.localizedCaseInsensitiveContains(query)
        }
    }
    var body: some View {
        let list = filtered
        let lookup = Dictionary(list.map { ($0.url,$0) }, uniquingKeysWith: { a,_ in a })
        let chosen = selection.compactMap { lookup[$0] }
        let removable = chosen.filter { $0.kind != "剪贴板" && !catalog.isFavorite($0) }
        return VStack(spacing:14) {
            HStack {
                Picker("",selection:$section) {
                    ForEach(["全部","截图","录屏","剪贴板","收藏","重复","最近删除"],id: \.self) { Text($0).tag($0) }
                }.labelsHidden().pickerStyle(.segmented)
                TextField("搜索文件名、日期和标签",text:$query).frame(width:195)
            }
            if section == "最近删除" {
                Text("删除后保留 7 天，之后移入系统废纸篓。恢复遇到同名文件时会保留两份。").foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVGrid(columns:[GridItem(.adaptive(minimum:162,maximum:240),spacing:14)],spacing:15) {
                    ForEach(list) { file in
                        MediaTile(file:file,selected:selection.contains(file.url),favorite:catalog.isFavorite(file),
                                  tag:catalog.tags[file.url.path] ?? "")
                            .onTapGesture(count:2) { NSWorkspace.shared.open(file.url) }
                            .onTapGesture {
                                if NSEvent.modifierFlags.contains(.command) {
                                    if selection.contains(file.url) { selection.removeAll { $0 == file.url } }
                                    else { selection.append(file.url) }
                                } else { selection = [file.url] }
                            }
                            .contextMenu {
                                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                                if section != "最近删除" {
                                    Button(catalog.isFavorite(file) ? "取消收藏" : "收藏") { catalog.star([file]) }
                                }
                            }
                    }
                }.padding(3)
            }
            .overlay {
                if list.isEmpty { ContentUnavailableView(section == "重复" ? "点击查重，查找内容相同的图片" : "暂无匹配素材", systemImage:"photo.stack") }
            }
            .task(id:list.map(\.url)) {
                let urls = list.map(\.url)
                let total = await Task.detached(priority:.utility) {
                    urls.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
                }.value
                if !Task.isCancelled { bytes = total; selection.removeAll { !urls.contains($0) } }
            }
            Divider()
            actions(chosen,removable)
            HStack {
                Text("\(list.count) 项 · \(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)) · 已选 \(chosen.count)")
                Spacer()
                Text(catalog.notice.isEmpty ? "⌘ 点选多项 · 双击打开 · 剪贴板图片随原历史保留" : catalog.notice).lineLimit(1)
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).background(Color(white:0.075)).tint(.mint)
        .onChange(of: shots.items.map(\.url)) { catalog.reloadTrash() }
        .onChange(of: movies.items.map(\.url)) { catalog.reloadTrash() }
        .onDisappear { analysis?.cancel() }
        .onChange(of:section) { selection.removeAll(); catalog.notice = "" }
        .sheet(isPresented:$comparing) {
            if chosen.count == 2 { MediaComparison(left:chosen[0].url,right:chosen[1].url) }
            else { Button("关闭") { comparing = false }.padding() }
        }
        .alert("将 \(removable.count) 项移入最近删除？",isPresented:$confirming) {
            Button("取消",role:.cancel) {}
            Button("移入最近删除",role:.destructive) {
                let targets = removable
                let groups = targets.map { ($0.url, $0.kind == "截图" ? shots.screenshotsTrashStagingDirectory : movies.recordingsTrashStagingDirectory) }
                guard let op = SafeFileUndoManager.shared.stageGroupedDeletion(groups, label: "删除素材") else { return }
                let refresh = {
                    shots.loadSavedScreenshots()
                    movies.loadSavedRecordings()
                    catalog.reloadTrash()
                }
                refresh()
                catalog.notice = "已移入最近删除 \(op.entries.count) 项 · 未移动 \(targets.count - op.entries.count) 项"
                ActionFeedbackCenter.shared.reportUndoable(id: op.id, title: "删除素材", operation: op, onAfterUndo: refresh)
                selection.removeAll()
            }
        } message: { Text("收藏和剪贴板原件会保留。") }
    }
    private func actions(_ chosen: [MaterialFile], _ removable: [MaterialFile]) -> some View {
        HStack {
            Button("全选") { selection = filtered.map(\.url) }.keyboardShortcut("a")
            Button("访达") { NSWorkspace.shared.activateFileViewerSelecting(chosen.map(\.url)) }.disabled(chosen.isEmpty)
            if section == "最近删除" {
                Button("恢复所选") { catalog.restore(chosen); selection.removeAll() }.disabled(chosen.isEmpty)
            } else {
                Button(chosen.allSatisfy({catalog.isFavorite($0)}) && !chosen.isEmpty ? "取消收藏" : "收藏") { catalog.star(chosen) }.disabled(chosen.isEmpty)
                Button("标签") { tag = chosen.first.flatMap { catalog.tags[$0.url.path] } ?? ""; editingTag = true }
                    .disabled(chosen.isEmpty)
                    .popover(isPresented:$editingTag) {
                        HStack {
                            TextField("标签（留空清除）",text:$tag).frame(width:160)
                            Button("保存") {
                                for f in chosen { catalog.tags[f.url.path] = tag.isEmpty ? nil : tag }
                                UserDefaults.standard.set(catalog.tags,forKey:"media.tags")
                                editingTag = false
                            }.keyboardShortcut(.defaultAction)
                        }.padding()
                    }
                Button("对比") { comparing = true }.disabled(chosen.count != 2 || chosen.contains { $0.isMovie })
                Spacer()
                if scanning { ProgressView().controlSize(.small) }
                Button("查重") { analyze(false) }.disabled(scanning)
                Button("文字索引") { analyze(true) }.disabled(scanning).help("在本机识别图片文字，索引仅本次窗口有效")
                Button("删除",role:.destructive) { confirming = true }.disabled(removable.isEmpty)
            }
        }.controlSize(.small)
    }
    private func analyze(_ recognize: Bool) {
        let input = files.filter { !$0.isMovie }.map(\.url)
        scanning = true
        analysis = Task {
            var failed = 0
            var seen = [Data:URL](), matches = Set<URL>(), words = [URL:String]()
            for url in input {
                guard !Task.isCancelled else { return }
                let result: (Data,String) = await Task.detached(priority:.utility) {
                    autoreleasepool {
                        if recognize {
                            let request = VNRecognizeTextRequest()
                            request.recognitionLanguages = ["zh-Hans","en-US"]
                            do { try VNImageRequestHandler(url:url,options:[:]).perform([request]) }
                            catch { return (Data([1]),"") }
                            return (Data(),request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator:" ") ?? "")
                        }
                        guard let data = try? Data(contentsOf:url,options:.mappedIfSafe) else { return (Data(),"") }
                        return (Data(SHA256.hash(data:data)),"")
                    }
                }.value
                if recognize {
                    if !result.0.isEmpty { failed += 1 }
                    else if !result.1.isEmpty { words[url] = result.1 }
                }
                else if !result.0.isEmpty {
                    if let old = seen[result.0] { matches.insert(old); matches.insert(url) }
                    seen[result.0] = url
                }
            }
            guard !Task.isCancelled else { return }
            scanning = false
            if recognize { ocr = words; catalog.notice = "已索引 \(words.count) 张 · 无文字 \(input.count - words.count - failed) · 失败 \(failed)" }
            else { duplicateURLs = matches; query = ""; section = "重复" }
        }
    }
}

private struct MediaTile: View {
    let file: MaterialFile
    let selected: Bool
    let favorite: Bool
    let tag: String
    @State private var image: NSImage?
    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            ZStack {
                Color.black.opacity(0.5)
                if let image { Image(nsImage:image).resizable().scaledToFit() }
                else { Image(systemName:file.isMovie ? "film" : "photo").foregroundStyle(.secondary) }
            }.frame(height:110).clipShape(RoundedRectangle(cornerRadius:8))
            Text(file.name).font(.callout).lineLimit(1).truncationMode(.middle)
            HStack(spacing:5) {
                if favorite { Image(systemName:"star.fill").foregroundStyle(.yellow) }
                Text(file.kind)
                Text(tag).foregroundStyle(.mint).lineLimit(1)
                Spacer()
                Text(file.date,format:.dateTime.month().day())
            }.font(.caption2).foregroundStyle(.secondary)
        }
        .padding(9).background(selected ? Color.mint.opacity(0.12) : Color.white.opacity(0.05),in:RoundedRectangle(cornerRadius:13))
        .overlay(RoundedRectangle(cornerRadius:13).stroke(selected ? Color.mint : Color.white.opacity(0.09),lineWidth:selected ? 2 : 1))
        .contentShape(Rectangle())
        .task(id:file.url) {
            let url = file.url
            if file.isMovie {
                let item = RecordingItem(id:url.path,url:url,fileName:file.name,createdAt:file.date,duration:0,fileSize:0,pixelWidth:0,pixelHeight:0,isExported:false)
                image = await ScreenRecorderManager.shared.loadThumbnailIfNeeded(for:item)
            } else {
                image = await Task.detached(priority:.utility) { MediaThumbCache.preview(url,size:420) }.value
            }
        }
    }
}

private struct MediaComparison: View {
    let left: URL
    let right: URL
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var x = 0.5
    @State private var zoom = 1.0
    @State private var pictures = [NSImage]()
    @State private var failed = false
    @State private var swapped = false

    var body: some View {
        VStack(spacing:15) {
            HStack {
                Picker("",selection:$mode) {
                    Text("滑动对比").tag(0)
                    Text("并排").tag(1)
                    Text("差异高亮").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width:265)
                Button { swapped.toggle() } label: { Image(systemName:"arrow.left.arrow.right") }
                Spacer()
                Image(systemName:"magnifyingglass")
                Slider(value:$zoom,in:1...4).frame(width:105)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Text((swapped ? right : left).lastPathComponent)
                Spacer()
                Text((swapped ? left : right).lastPathComponent)
            }.font(.caption).lineLimit(1).truncationMode(.middle)
            GeometryReader { geo in
                if pictures.count == 3 {
                    ScrollView([.horizontal,.vertical]) {
                        let size = CGSize(width:geo.size.width * zoom,height:geo.size.height * zoom)
                        let a = swapped ? 1 : 0
                        if mode == 1 {
                            HStack(spacing:2) {
                                photo(a,size.width/2-1,size.height)
                                photo(1-a,size.width/2-1,size.height)
                            }
                        } else if mode == 2 {
                            photo(2,size.width,size.height)
                        } else {
                            ZStack(alignment:.leading) {
                                photo(1-a,size.width,size.height)
                                photo(a,size.width,size.height).mask(alignment:.leading) { Rectangle().frame(width:size.width*x) }
                                Rectangle().fill(.mint).frame(width:2).overlay {
                                    Image(systemName:"arrow.left.and.right").padding(7).background(.black,in:Circle()).fixedSize()
                                }.offset(x:size.width*x-1)
                            }.frame(width:size.width,height:size.height).contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance:0).onChanged { x = min(1,max(0,$0.location.x / size.width)) })
                        }
                    }
                } else if failed { Text("图片无法读取，请重新选择") }
                else { ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity) }
            }
            Text(mode == 2 ? "相同区域呈黑色，差异按亮度增强。预览按比例居中，长边最多 3072 像素。" : "拖动分隔线比较 · 放大后可滚动查看细节")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(width:790,height:490)
        .task {
            let urls = [left,right]
            pictures = await Task.detached(priority:.userInitiated) { Self.compare(urls) }.value
            failed = pictures.isEmpty
        }
    }
    private func photo(_ n:Int,_ w:CGFloat,_ h:CGFloat) -> some View {
        Image(nsImage:pictures[n]).resizable().scaledToFit().frame(width:w,height:h).background(Color.black)
    }
    private nonisolated static func compare(_ urls:[URL]) -> [NSImage] {
        let pair = urls.compactMap { MediaThumbCache.preview($0,size:3072)?.cgImage(forProposedRect:nil,context:nil,hints:nil) }
        guard pair.count == 2 else { return [] }
        let rect = CGRect(x:0,y:0,width:max(pair[0].width,pair[1].width),height:max(pair[0].height,pair[1].height))
        let layers = pair.map { cg in
            CIImage(cgImage:cg).transformed(by:CGAffineTransform(translationX:floor((rect.width-CGFloat(cg.width))/2),y:floor((rect.height-CGFloat(cg.height))/2)))
                .composited(over:CIImage(color:.black).cropped(to:rect))
        }
        let diff = layers[0].applyingFilter("CIDifferenceBlendMode",parameters:[kCIInputBackgroundImageKey:layers[1]])
            .applyingFilter("CIExposureAdjust",parameters:[kCIInputEVKey:2])
        let context = CIContext()
        let result = (layers + [diff]).compactMap { context.createCGImage($0,from:rect) }.map { NSImage(cgImage:$0,size:.zero) }
        return result.count == 3 ? result : []
    }
}

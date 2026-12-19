//
//  ScreenshotAnnotationWindow.swift
//  boringNotch
//
//  Minimal dark floating screenshot annotator (1:1 Windows ScreenshotAnnotatorWindow):
//  - 6 tools: Rect (1), Arrow (2), Pen (3), Highlighter (4), Pixel Mosaic (5), Step Badge (6)
//  - 5 colors + 3 stroke sizes + Undo (⌘Z) + Clear
//  - Renders all strokes & irreversible pixel mosaic onto full-resolution CGImage
//  - "Copy & Close" copies to clipboard and updates gallery card & pinned windows in-place
//

import AppKit
import CoreGraphics
import ImageIO
import SwiftUI

enum ScreenshotAnnotTool: String, CaseIterable, Identifiable {
    case rect = "矩形"
    case arrow = "箭头"
    case pen = "画笔"
    case highlight = "荧光"
    case mosaic = "马赛克"
    case step = "序号①"

    var id: String { rawValue }
}

struct ScreenshotAnnotStroke: Identifiable {
    let id = UUID()
    let tool: ScreenshotAnnotTool
    let color: NSColor
    let thicknessPx: CGFloat
    var startPx: CGPoint
    var endPx: CGPoint
    var pointsPx: [CGPoint]
    let stepNumber: Int
}

@MainActor
final class ScreenshotAnnotationManager {
    static let shared = ScreenshotAnnotationManager()

    private var activeController: ScreenshotAnnotationWindowController?

    private init() {}

    func openAnnotator(for url: URL) {
        activeController?.close()
        activeController = nil

        guard let cgImage = Self.loadFullResolutionCGImage(from: url) else {
            ImageToolsManager.shared.showToast("无法读取图片文件", isError: true)
            return
        }

        let controller = ScreenshotAnnotationWindowController(
            sourceURL: url,
            originalCGImage: cgImage,
            onClosed: { [weak self] closed in
                if self?.activeController === closed {
                    self?.activeController = nil
                }
            }
        )
        activeController = controller
        controller.show()
    }

    private static func loadFullResolutionCGImage(from url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let orient = props[kCGImagePropertyOrientation] as? UInt32,
           orient != 1 {
            // Respect EXIF orientation cleanly at full pixel dimensions
            let maxW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 4096
            let maxH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 4096
            var orientedOpts = opts
            orientedOpts[kCGImageSourceThumbnailMaxPixelSize] = max(maxW, maxH)
            if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, orientedOpts as CFDictionary) {
                return img
            }
        }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: true] as CFDictionary)
    }
}

// MARK: - Window Controller

@MainActor
private final class ScreenshotAnnotationWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let viewModel: ScreenshotAnnotatorViewModel
    private let onClosed: (ScreenshotAnnotationWindowController) -> Void
    private var keyMonitor: Any?

    init(
        sourceURL: URL,
        originalCGImage: CGImage,
        onClosed: @escaping (ScreenshotAnnotationWindowController) -> Void
    ) {
        self.onClosed = onClosed
        self.viewModel = ScreenshotAnnotatorViewModel(sourceURL: sourceURL, originalCGImage: originalCGImage)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let imgW = CGFloat(max(1, originalCGImage.width))
        let imgH = CGFloat(max(1, originalCGImage.height))
        let scaleFactor = screen?.backingScaleFactor ?? 2.0
        let logicalW = imgW / max(1.0, scaleFactor)
        let logicalH = imgH / max(1.0, scaleFactor)

        let maxW = max(760, visible.width * 0.84)
        let maxH = max(500, visible.height * 0.84)
        let fit = min(1.0, min((maxW - 44) / max(1, logicalW), (maxH - 160) / max(1, logicalH)))
        let winW = min(maxW, max(760, round(logicalW * fit + 48)))
        let winH = min(maxH, max(500, round(logicalH * fit + 168)))
        let origin = NSPoint(
            x: round(visible.midX - winW / 2),
            y: round(visible.midY - winH / 2)
        )

        let win = NSWindow(
            contentRect: NSRect(origin: origin, size: NSSize(width: winW, height: winH)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "灵屿 · 截图快速标注"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1.0)
        win.minSize = NSSize(width: 740, height: 480)
        win.level = .floating
        win.isReleasedWhenClosed = false
        self.window = win
        super.init()

        win.delegate = self

        let rootView = ScreenshotAnnotatorRootView(
            vm: viewModel,
            onRequestClose: { [weak self] in
                self?.close()
            }
        )
        win.contentView = NSHostingView(rootView: rootView)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window.isKeyWindow else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            if event.keyCode == 53 { // Esc
                self.close()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                self.viewModel.copyAndCommit { [weak self] in
                    self?.close()
                }
                return nil
            }
            if mods.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
                self.viewModel.undo()
                return nil
            }
            if mods.isEmpty, let ch = event.charactersIgnoringModifiers {
                switch ch {
                case "1": self.viewModel.activeTool = .rect; return nil
                case "2": self.viewModel.activeTool = .arrow; return nil
                case "3": self.viewModel.activeTool = .pen; return nil
                case "4": self.viewModel.activeTool = .highlight; return nil
                case "5": self.viewModel.activeTool = .mosaic; return nil
                case "6": self.viewModel.activeTool = .step; return nil
                default: break
                }
            }
            return event
        }
    }

    func close() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
        window.orderOut(nil)
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
        onClosed(self)
    }
}

// MARK: - ViewModel & Full-Res CoreGraphics Renderer

@MainActor
private final class ScreenshotAnnotatorViewModel: ObservableObject {
    static let palette: [NSColor] = [
        NSColor(red: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1),
        NSColor(red: 245 / 255, green: 158 / 255, blue: 11 / 255, alpha: 1),
        NSColor(red: 56 / 255, green: 189 / 255, blue: 248 / 255, alpha: 1),
        NSColor(red: 34 / 255, green: 197 / 255, blue: 94 / 255, alpha: 1),
        NSColor.white
    ]

    let sourceURL: URL
    let originalCGImage: CGImage
    let pixelWidth: Int
    let pixelHeight: Int

    @Published var activeTool: ScreenshotAnnotTool = .rect
    @Published var activeColorIndex: Int = 0
    @Published var sizeLevel: CGFloat = 5.0
    @Published var strokes: [ScreenshotAnnotStroke] = []
    @Published var draftStroke: ScreenshotAnnotStroke? = nil
    @Published var previewBaseImage: NSImage
    @Published var toastMessage: String? = nil

    private var toastTask: Task<Void, Never>?

    init(sourceURL: URL, originalCGImage: CGImage) {
        self.sourceURL = sourceURL
        self.originalCGImage = originalCGImage
        self.pixelWidth = max(1, originalCGImage.width)
        self.pixelHeight = max(1, originalCGImage.height)
        self.previewBaseImage = NSImage(cgImage: originalCGImage, size: NSSize(width: pixelWidth, height: pixelHeight))
    }

    var activeColor: NSColor {
        Self.palette[min(max(0, activeColorIndex), Self.palette.count - 1)]
    }

    var effectiveThicknessPx: CGFloat {
        let factor = min(2.8, max(0.75, CGFloat(max(pixelWidth, pixelHeight)) / 1100.0))
        return sizeLevel * factor
    }

    func beginStroke(atPx pt: CGPoint) {
        let clamped = clampPx(pt)
        if activeTool == .step {
            let nextNum = strokes.filter { $0.tool == .step }.count + 1
            strokes.append(ScreenshotAnnotStroke(
                tool: .step,
                color: activeColor,
                thicknessPx: effectiveThicknessPx,
                startPx: clamped,
                endPx: clamped,
                pointsPx: [clamped],
                stepNumber: nextNum
            ))
            return
        }

        draftStroke = ScreenshotAnnotStroke(
            tool: activeTool,
            color: activeColor,
            thicknessPx: effectiveThicknessPx,
            startPx: clamped,
            endPx: clamped,
            pointsPx: [clamped],
            stepNumber: 0
        )
    }

    func updateStroke(atPx pt: CGPoint) {
        guard var draft = draftStroke else { return }
        let clamped = clampPx(pt)
        draft.endPx = clamped
        if draft.tool == .pen || draft.tool == .highlight {
            if let last = draft.pointsPx.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 1.5 {
                draft.pointsPx.append(clamped)
            }
        }
        draftStroke = draft
    }

    func finishStroke(atPx pt: CGPoint) {
        guard var draft = draftStroke else { return }
        let clamped = clampPx(pt)
        draft.endPx = clamped

        let valid: Bool
        switch draft.tool {
        case .pen, .highlight:
            valid = draft.pointsPx.count >= 2
        default:
            valid = abs(draft.endPx.x - draft.startPx.x) >= 4 || abs(draft.endPx.y - draft.startPx.y) >= 4
        }

        draftStroke = nil
        if valid {
            strokes.append(draft)
            if draft.tool == .mosaic {
                refreshMosaicPreview()
            }
        }
    }

    func undo() {
        guard let removed = strokes.popLast() else { return }
        if removed.tool == .mosaic {
            refreshMosaicPreview()
        }
    }

    func clearAll() {
        let hadMosaic = strokes.contains(where: { $0.tool == .mosaic })
        strokes.removeAll()
        draftStroke = nil
        if hadMosaic {
            previewBaseImage = NSImage(cgImage: originalCGImage, size: NSSize(width: pixelWidth, height: pixelHeight))
        }
    }

    var isInsideScreenshotsLibrary: Bool {
        let dirPath = ScreenshotManager.shared.screenshotsDirectory.standardizedFileURL.path
        let targetPath = sourceURL.standardizedFileURL.path
        return targetPath.hasPrefix(dirPath)
    }

    func saveToDesktop() {
        guard let png = renderFinalPNGData() else {
            showToast("导出失败")
            return
        }
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        Task { @MainActor [weak self] in
            let saved = await XPCHelperClient.shared.saveScreenshotToDesktop(fileName: "\(stem)_标注.png", data: png)
            if saved != nil {
                self?.showToast("已另存标注图片到桌面")
            } else {
                self?.showToast("另存到桌面失败")
            }
        }
    }

    func saveCopyToLibrary() {
        guard let png = renderFinalPNGData() else {
            showToast("保存副本失败")
            return
        }
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        Task { @MainActor [weak self] in
            let created = await ScreenshotManager.shared.ingestGeneratedPNG(
                png,
                prefix: "\(stem)_标注",
                alwaysCopyToClipboard: false
            )
            if created != nil {
                self?.showToast("已保存副本到截录库（原图未改动）")
            } else {
                self?.showToast("保存副本失败")
            }
        }
    }

    func overwriteOriginal(onDone: @escaping () -> Void) {
        guard isInsideScreenshotsLibrary else {
            showToast("仅支持覆盖灵屿截录库内的原图")
            return
        }
        guard let cgOut = renderFinalCGImage(), let png = Self.encodePNG(cgOut) else {
            showToast("生成标注图片失败")
            return
        }
        let nsOut = NSImage(cgImage: cgOut, size: NSSize(width: pixelWidth, height: pixelHeight))
        ScreenshotManager.shared.replaceScreenshotData(at: sourceURL, pngData: png, updatedImage: nsOut)
        PinnedImageManager.shared.refreshImageIfMatching(url: sourceURL, newImage: nsOut)
        ImageToolsManager.shared.showToast("已覆盖原图")
        onDone()
    }

    func copyAndCommit(onDone: @escaping () -> Void) {
        guard let cgOut = renderFinalCGImage() else {
            onDone()
            return
        }

        guard let png = Self.encodePNG(cgOut) else { return }
        let nsOut = NSImage(cgImage: cgOut, size: NSSize(width: pixelWidth, height: pixelHeight))
        let pb = NSPasteboard.general
        pb.clearContents()
        let pbItem = NSPasteboardItem()
        pbItem.setData(png, forType: .png)
        if let tiff = nsOut.tiffRepresentation {
            pbItem.setData(tiff, forType: .tiff)
        }
        guard pb.writeObjects([pbItem]) else {
            ImageToolsManager.shared.showToast("复制失败，请重试")
            return
        }
        ImageToolsManager.shared.showToast("已复制标注图片到剪贴板（原图未改动）")
        onDone()
    }

    private func showToast(_ msg: String) {
        toastTask?.cancel()
        toastMessage = msg
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    private func clampPx(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(0, pt.x), CGFloat(pixelWidth)),
            y: min(max(0, pt.y), CGFloat(pixelHeight))
        )
    }

    private func refreshMosaicPreview() {
        let mosaics = strokes.filter { $0.tool == .mosaic }
        if mosaics.isEmpty {
            previewBaseImage = NSImage(cgImage: originalCGImage, size: NSSize(width: pixelWidth, height: pixelHeight))
            return
        }
        if let cg = Self.renderMosaicPixels(base: originalCGImage, mosaics: mosaics) {
            previewBaseImage = NSImage(cgImage: cg, size: NSSize(width: pixelWidth, height: pixelHeight))
        }
    }

    private func renderFinalPNGData() -> Data? {
        guard let cg = renderFinalCGImage() else { return nil }
        return Self.encodePNG(cg)
    }

    private static func encodePNG(_ cgImage: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    private func renderFinalCGImage() -> CGImage? {
        let mosaics = strokes.filter { $0.tool == .mosaic }
        let baseCG = mosaics.isEmpty
            ? originalCGImage
            : (Self.renderMosaicPixels(base: originalCGImage, mosaics: mosaics) ?? originalCGImage)

        let w = baseCG.width
        let h = baseCG.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return baseCG }

        ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Flip coordinate system to top-left origin so drawing math matches SwiftUI Canvas 1:1
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        for s in strokes where s.tool != .mosaic {
            Self.drawStroke(s, in: ctx)
        }

        return ctx.makeImage()
    }

    private static func renderMosaicPixels(base: CGImage, mosaics: [ScreenshotAnnotStroke]) -> CGImage? {
        let w = base.width
        let h = base.height
        let bytesPerRow = w * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return base }

        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))

        for s in mosaics {
            let rect = normalizedRect(s.startPx, s.endPx)
            let x0 = max(0, min(w - 1, Int(floor(rect.minX))))
            let y0 = max(0, min(h - 1, Int(floor(rect.minY))))
            let x1 = max(0, min(w, Int(ceil(rect.maxX))))
            let y1 = max(0, min(h, Int(ceil(rect.maxY))))
            guard x1 - x0 >= 2, y1 - y0 >= 2 else { continue }

            let block = max(8, min(28, Int(round(s.thicknessPx * 2.6))))
            var by = y0
            while by < y1 {
                let bh = min(block, y1 - by)
                var bx = x0
                while bx < x1 {
                    let bw = min(block, x1 - bx)
                    var sumR = 0, sumG = 0, sumB = 0, sumA = 0, count = 0
                    for py in by..<(by + bh) {
                        let rowOff = py * bytesPerRow
                        for px in bx..<(bx + bw) {
                            let idx = rowOff + px * 4
                            sumR += Int(buffer[idx])
                            sumG += Int(buffer[idx + 1])
                            sumB += Int(buffer[idx + 2])
                            sumA += Int(buffer[idx + 3])
                            count += 1
                        }
                    }
                    if count > 0 {
                        let r = UInt8(sumR / count)
                        let g = UInt8(sumG / count)
                        let b = UInt8(sumB / count)
                        let a = UInt8(sumA / count)
                        for py in by..<(by + bh) {
                            let rowOff = py * bytesPerRow
                            for px in bx..<(bx + bw) {
                                let idx = rowOff + px * 4
                                buffer[idx] = r
                                buffer[idx + 1] = g
                                buffer[idx + 2] = b
                                buffer[idx + 3] = a
                            }
                        }
                    }
                    bx += block
                }
                by += block
            }
        }

        return ctx.makeImage()
    }

    private static func drawStroke(_ s: ScreenshotAnnotStroke, in ctx: CGContext) {
        let cgColor = s.color.cgColor
        let lw = s.thicknessPx

        switch s.tool {
        case .rect:
            let r = normalizedRect(s.startPx, s.endPx)
            guard r.width >= 1, r.height >= 1 else { return }
            let radius = min(lw * 1.1, min(r.width, r.height) / 2)
            let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setStrokeColor(cgColor)
            ctx.setLineWidth(lw)
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()

        case .arrow:
            let (shaftEnd, p1, p2) = arrowGeometry(start: s.startPx, end: s.endPx, thickness: lw)
            ctx.setStrokeColor(cgColor)
            ctx.setLineWidth(lw)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: s.startPx)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()

            ctx.setFillColor(cgColor)
            ctx.beginPath()
            ctx.move(to: s.endPx)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()

        case .pen, .highlight:
            guard s.pointsPx.count >= 2 else { return }
            let isHL = (s.tool == .highlight)
            ctx.setStrokeColor(isHL ? s.color.withAlphaComponent(0.43).cgColor : cgColor)
            ctx.setLineWidth(isHL ? lw * 3.4 : lw)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: s.pointsPx[0])
            for pt in s.pointsPx.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()

        case .step:
            let d = max(22, lw * 5.2)
            let circleRect = CGRect(x: s.startPx.x - d / 2, y: s.startPx.y - d / 2, width: d, height: d)
            ctx.setFillColor(cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(max(1.5, lw * 0.35))
            ctx.strokeEllipse(in: circleRect)

            let textColor: NSColor = isLightColor(s.color) ? .black : .white
            let font = NSFont.systemFont(ofSize: d * 0.56, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor
            ]
            let label = NSAttributedString(string: "\(s.stepNumber)", attributes: attrs)
            let size = label.size()
            let drawPt = CGPoint(x: s.startPx.x - size.width / 2, y: s.startPx.y - size.height / 2)

            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.current = nsCtx
            label.draw(at: drawPt)
            NSGraphicsContext.restoreGraphicsState()

        case .mosaic:
            break
        }
    }

    static func normalizedRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }

    static func arrowGeometry(start: CGPoint, end: CGPoint, thickness: CGFloat) -> (CGPoint, CGPoint, CGPoint) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len >= 1 else { return (end, end, end) }
        let ux = dx / len
        let uy = dy / len
        let headLen = min(len * 0.45, max(14, thickness * 3.8))
        let halfW = headLen * 0.48
        let baseCenter = CGPoint(x: end.x - ux * headLen, y: end.y - uy * headLen)
        let shaftEnd = CGPoint(x: end.x - ux * (headLen * 0.75), y: end.y - uy * (headLen * 0.75))
        let left = CGPoint(x: baseCenter.x - uy * halfW, y: baseCenter.y + ux * halfW)
        let right = CGPoint(x: baseCenter.x + uy * halfW, y: baseCenter.y - ux * halfW)
        return (shaftEnd, left, right)
    }

    static func isLightColor(_ nsColor: NSColor) -> Bool {
        guard let rgb = nsColor.usingColorSpace(.deviceRGB) else { return false }
        return (0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent) > 0.76
    }
}

// MARK: - SwiftUI Editor UI

private struct ScreenshotAnnotatorRootView: View {
    @ObservedObject var vm: ScreenshotAnnotatorViewModel
    let onRequestClose: () -> Void
    @State private var stepPlacedInGesture: Bool = false
    @State private var confirmOverwrite: Bool = false

    private let sizeOptions: [(label: String, value: CGFloat)] = [
        ("细", 3.0),
        ("中", 5.0),
        ("粗", 9.0)
    ]

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            toolbar
            canvasStage
            bottomBar
        }
        .background(Color(red: 0.05, green: 0.06, blue: 0.09))
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            Spacer().frame(width: 58) // clear macOS traffic lights
            Image(systemName: "pencil.tip.crop.circle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.cyan)
            Text("截图快速标注")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Text("\(vm.pixelWidth) × \(vm.pixelHeight)")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.72))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.white.opacity(0.10)))
            Spacer()
        }
        .frame(height: 36)
        .padding(.horizontal, 12)
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            // 6 tools
            HStack(spacing: 4) {
                ForEach(Array(ScreenshotAnnotTool.allCases.enumerated()), id: \.element.id) { idx, tool in
                    let active = vm.activeTool == tool
                    Button {
                        vm.activeTool = tool
                    } label: {
                        Text(tool.rawValue)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? .white : .white.opacity(0.78))
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(
                                Capsule().fill(active ? Color.cyan.opacity(0.28) : Color.white.opacity(0.07))
                            )
                            .overlay(
                                Capsule().strokeBorder(active ? Color.cyan : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(tool.rawValue) (快捷键 \(idx + 1))")
                }
            }

            Divider().frame(height: 16).opacity(0.25)

            // 5 color dots
            HStack(spacing: 5) {
                ForEach(Array(ScreenshotAnnotatorViewModel.palette.enumerated()), id: \.offset) { idx, nsColor in
                    let active = vm.activeColorIndex == idx
                    Button {
                        vm.activeColorIndex = idx
                    } label: {
                        Circle()
                            .fill(Color(nsColor: nsColor))
                            .frame(width: 18, height: 18)
                            .overlay(
                                Circle().strokeBorder(
                                    active ? Color.white : Color.white.opacity(0.32),
                                    lineWidth: active ? 2.2 : 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider().frame(height: 16).opacity(0.25)

            // 3 stroke weights
            HStack(spacing: 3) {
                ForEach(sizeOptions, id: \.value) { opt in
                    let active = abs(vm.sizeLevel - opt.value) < 0.1
                    Button {
                        vm.sizeLevel = opt.value
                    } label: {
                        Text(opt.label)
                            .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? .white : .gray)
                            .padding(.horizontal, 7)
                            .frame(height: 23)
                            .background(Capsule().fill(active ? Color.white.opacity(0.20) : Color.white.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 4)

            // Undo & Clear
            Button {
                vm.undo()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10, weight: .semibold))
                    Text("撤销")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.white.opacity(vm.strokes.isEmpty ? 0.35 : 0.9))
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .disabled(vm.strokes.isEmpty)
            .help("撤销上一步 (⌘Z)")

            Button {
                vm.clearAll()
            } label: {
                Text("清空")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.red.opacity(vm.strokes.isEmpty ? 0.35 : 0.9))
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(Capsule().fill(Color.red.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .disabled(vm.strokes.isEmpty)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(Color.white.opacity(0.05))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1) }
    }

    private var canvasStage: some View {
        ZStack {
            Color(red: 0.03, green: 0.035, blue: 0.05)

            GeometryReader { outer in
                let imgAspect = CGFloat(vm.pixelWidth) / CGFloat(max(1, vm.pixelHeight))
                let availW = max(1, outer.size.width - 24)
                let availH = max(1, outer.size.height - 20)
                let displaySize: CGSize = {
                    if availW / availH > imgAspect {
                        return CGSize(width: availH * imgAspect, height: availH)
                    } else {
                        return CGSize(width: availW, height: availW / imgAspect)
                    }
                }()
                let scaleToPx = CGFloat(vm.pixelWidth) / max(1, displaySize.width)

                ZStack {
                    Image(nsImage: vm.previewBaseImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: displaySize.width, height: displaySize.height)

                    Canvas { context, size in
                        let pxToDisp = size.width / CGFloat(max(1, vm.pixelWidth))
                        let all = vm.draftStroke != nil ? vm.strokes + [vm.draftStroke!] : vm.strokes
                        for s in all {
                            drawPreviewStroke(s, isDraft: s.id == vm.draftStroke?.id, scale: pxToDisp, in: &context)
                        }
                    }
                    .frame(width: displaySize.width, height: displaySize.height)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                let px = CGPoint(x: val.location.x * scaleToPx, y: val.location.y * scaleToPx)
                                if vm.activeTool == .step {
                                    if !stepPlacedInGesture {
                                        stepPlacedInGesture = true
                                        vm.beginStroke(atPx: px)
                                    }
                                } else if vm.draftStroke == nil {
                                    vm.beginStroke(atPx: px)
                                } else {
                                    vm.updateStroke(atPx: px)
                                }
                            }
                            .onEnded { val in
                                let px = CGPoint(x: val.location.x * scaleToPx, y: val.location.y * scaleToPx)
                                if vm.activeTool == .step {
                                    stepPlacedInGesture = false
                                    return
                                }
                                vm.finishStroke(atPx: px)
                            }
                    )
                }
                .frame(width: displaySize.width, height: displaySize.height)
                .shadow(color: .black.opacity(0.55), radius: 14, y: 4)
                .position(x: outer.size.width / 2, y: outer.size.height / 2)
            }

            if let toast = vm.toastMessage {
                VStack {
                    Text(toast)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.black.opacity(0.84)))
                        .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.55), lineWidth: 1))
                        .padding(.top, 12)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func drawPreviewStroke(_ s: ScreenshotAnnotStroke, isDraft: Bool, scale: CGFloat, in ctx: inout GraphicsContext) {
        let color = Color(nsColor: s.color)
        let lw = max(1.2, s.thicknessPx * scale)

        switch s.tool {
        case .mosaic:
            if isDraft {
                let r = ScreenshotAnnotatorViewModel.normalizedRect(
                    CGPoint(x: s.startPx.x * scale, y: s.startPx.y * scale),
                    CGPoint(x: s.endPx.x * scale, y: s.endPx.y * scale)
                )
                ctx.fill(Path(r), with: .color(Color.cyan.opacity(0.14)))
                ctx.stroke(Path(r), with: .color(.cyan), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            }

        case .rect:
            let r = ScreenshotAnnotatorViewModel.normalizedRect(
                CGPoint(x: s.startPx.x * scale, y: s.startPx.y * scale),
                CGPoint(x: s.endPx.x * scale, y: s.endPx.y * scale)
            )
            let radius = min(lw * 1.1, min(r.width, r.height) / 2)
            ctx.stroke(Path(roundedRect: r, cornerRadius: radius), with: .color(color), lineWidth: lw)

        case .arrow:
            let pStart = CGPoint(x: s.startPx.x * scale, y: s.startPx.y * scale)
            let pEnd = CGPoint(x: s.endPx.x * scale, y: s.endPx.y * scale)
            let (shaftEnd, p1, p2) = ScreenshotAnnotatorViewModel.arrowGeometry(start: pStart, end: pEnd, thickness: lw)
            var shaft = Path()
            shaft.move(to: pStart)
            shaft.addLine(to: shaftEnd)
            ctx.stroke(shaft, with: .color(color), style: StrokeStyle(lineWidth: lw, lineCap: .round))

            var head = Path()
            head.move(to: pEnd)
            head.addLine(to: p1)
            head.addLine(to: p2)
            head.closeSubpath()
            ctx.fill(head, with: .color(color))

        case .pen, .highlight:
            guard s.pointsPx.count >= 2 else { return }
            let isHL = (s.tool == .highlight)
            var path = Path()
            path.move(to: CGPoint(x: s.pointsPx[0].x * scale, y: s.pointsPx[0].y * scale))
            for pt in s.pointsPx.dropFirst() {
                path.addLine(to: CGPoint(x: pt.x * scale, y: pt.y * scale))
            }
            ctx.stroke(
                path,
                with: .color(isHL ? color.opacity(0.43) : color),
                style: StrokeStyle(lineWidth: isHL ? lw * 3.4 : lw, lineCap: .round, lineJoin: .round)
            )

        case .step:
            let center = CGPoint(x: s.startPx.x * scale, y: s.startPx.y * scale)
            let d = max(18, lw * 5.2)
            let rect = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
            ctx.fill(Path(ellipseIn: rect), with: .color(color))
            ctx.stroke(Path(ellipseIn: rect), with: .color(.white), lineWidth: max(1.2, lw * 0.35))
            let txtColor: Color = ScreenshotAnnotatorViewModel.isLightColor(s.color) ? .black : .white
            let resolved = ctx.resolve(Text("\(s.stepNumber)").font(.system(size: d * 0.56, weight: .bold)).foregroundColor(txtColor))
            ctx.draw(resolved, at: center, anchor: .center)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Text("1–6 工具 · ⌘Z 撤销 · Enter 复制 · Esc 取消")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer()

            if vm.isInsideScreenshotsLibrary {
                Button {
                    confirmOverwrite = true
                } label: {
                    Text("覆盖原图")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 12)
                        .frame(height: 29)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .disabled(vm.strokes.isEmpty)
                .confirmationDialog("确定覆盖原图？", isPresented: $confirmOverwrite, titleVisibility: .visible) {
                    Button("覆盖原图", role: .destructive) {
                        vm.overwriteOriginal(onDone: onRequestClose)
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("原图文件将被标注结果替换，此操作无法撤销。建议优先使用「保存副本」或「复制并关闭」。")
                }
            }

            Button {
                vm.saveCopyToLibrary()
            } label: {
                Text("保存副本")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 29)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)

            Button {
                vm.saveToDesktop()
            } label: {
                Text("另存到桌面")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .frame(height: 29)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)

            Button {
                vm.copyAndCommit(onDone: onRequestClose)
            } label: {
                Text("复制并关闭 (⏎)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.02, green: 0.07, blue: 0.11))
                    .padding(.horizontal, 15)
                    .frame(height: 29)
                    .background(Capsule().fill(Color.cyan))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Color.white.opacity(0.04))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1) }
    }
}

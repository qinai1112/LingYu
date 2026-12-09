//
//  ImageToolsManager.swift
//  boringNotch
//
//  Offline native Apple image utilities integrated into Screenshots & Clipboard:
//  - Background removal (Vision VNGenerateForegroundInstanceMaskRequest, macOS 14+)
//  - Pure OCR text extraction to clipboard (Vision VNRecognizeTextRequest)
//  - Image compression & format conversion (JPG / HEIC / PNG) + multi-image PDF export (PDFKit)
//  - QR/Barcode detection (Vision) + floating scannable QR code generator popup (CoreImage)
//

import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

enum ImageExportPreset {
    case compressJPEG
    case compactJPEG
    case heic
    case png

    var fileExtension: String {
        switch self {
        case .compressJPEG, .compactJPEG: return "jpg"
        case .heic: return "heic"
        case .png: return "png"
        }
    }

    var suffix: String {
        switch self {
        case .compressJPEG: return "压缩"
        case .compactJPEG: return "省流小图"
        case .heic: return "HEIC"
        case .png: return "PNG"
        }
    }

    var utTypeIdentifier: CFString {
        switch self {
        case .compressJPEG, .compactJPEG: return UTType.jpeg.identifier as CFString
        case .heic: return UTType.heic.identifier as CFString
        case .png: return UTType.png.identifier as CFString
        }
    }

    var quality: CGFloat? {
        switch self {
        case .compressJPEG: return 0.78
        case .compactJPEG: return 0.62
        case .heic: return 0.80
        case .png: return nil
        }
    }

    var maxPixelDimension: Int? {
        switch self {
        case .compactJPEG: return 1600
        default: return nil
        }
    }

    var requiresOpaqueBackground: Bool {
        switch self {
        case .compressJPEG, .compactJPEG: return true
        default: return false
        }
    }
}

struct ImageToolToast: Equatable {
    let id = UUID()
    let message: String
    let isError: Bool
    let actionTitle: String?
    let actionURL: URL?
}

@MainActor
final class ImageToolsManager: ObservableObject {
    static let shared = ImageToolsManager()

    @Published private(set) var isBusy: Bool = false
    @Published private(set) var busyLabel: String = ""
    @Published private(set) var toast: ImageToolToast? = nil

    private var toastClearTask: Task<Void, Never>?
    private var qrPopupController: QRCodePopupController?
    private var activeMenuTarget: ClosureMenuTarget?

    private init() {}

    // MARK: - Toast Feedback

    func showToast(_ message: String, isError: Bool = false, actionTitle: String? = nil, actionURL: URL? = nil) {
        toastClearTask?.cancel()
        let entry = ImageToolToast(
            message: message,
            isError: isError,
            actionTitle: actionTitle,
            actionURL: actionURL
        )
        withAnimation(.easeInOut(duration: 0.16)) {
            toast = entry
        }
        let duration: Double = (actionURL != nil) ? 6.5 : 3.5
        toastClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self, self.toast?.id == entry.id else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                self.toast = nil
            }
        }
    }

    func openToastAction() {
        guard let url = toast?.actionURL else { return }
        if url.isFileURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
        toast = nil
    }

    func dismissToast() {
        toastClearTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            toast = nil
        }
    }

    // MARK: - 5. One-Click Offline Background Removal (Vision)

    func removeBackground(from imageURL: URL, addToScreenshots: Bool = true) async {
        guard !isBusy else { return }
        if #available(macOS 14.0, *) {
            isBusy = true
            busyLabel = "正在离线抠图…"
            defer {
                isBusy = false
                busyLabel = ""
            }

            let pngData: Data? = await Task.detached(priority: .userInitiated) {
                Self.performForegroundCutoutPNG(imageURL: imageURL)
            }.value

            guard let pngData, !pngData.isEmpty else {
                showToast("未在图片中识别到可抠出的主体", isError: true)
                return
            }

            // Copy transparent PNG directly to pasteboard
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(pngData, forType: .png)
            if let nsImage = NSImage(data: pngData) {
                pb.writeObjects([nsImage])
            }

            if addToScreenshots {
                let stem = imageURL.deletingPathExtension().lastPathComponent
                let outName = "\(stem)_去背景.png"
                _ = await ScreenshotManager.shared.addProcessedImage(data: pngData, suggestedFileName: outName)
                showToast("已抠图去背景并复制（已存入截图）")
            } else {
                showToast("已抠图去背景并复制到剪贴板")
            }
        } else {
            showToast("一键抠图需要 macOS 14 及以上系统", isError: true)
        }
    }

    @available(macOS 14.0, *)
    private nonisolated static func performForegroundCutoutPNG(imageURL: URL) -> Data? {
        guard let ciInput = CIImage(contentsOf: imageURL, options: [.applyOrientationProperty: true]) else { return nil }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(ciImage: ciInput, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else {
                return nil
            }
            let maskedBuffer = try observation.generateMaskedImage(
                ofInstances: observation.allInstances,
                from: handler,
                croppedToInstancesExtent: true
            )
            let outputCI = CIImage(cvPixelBuffer: maskedBuffer)
            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            guard let cgImage = ciContext.createCGImage(outputCI, from: outputCI.extent) else {
                return nil
            }
            return encodeCGImage(cgImage, utType: UTType.png.identifier as CFString, quality: nil)
        } catch {
            NSLog("❌ Vision cutout failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 6. Pure OCR Text Extraction (Copy Only, No Translation)

    func extractTextOnly(from imageURL: URL) async {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "正在识别文字…"
        defer {
            isBusy = false
            busyLabel = ""
        }

        let extracted: String? = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                guard let results = request.results, !results.isEmpty else { return nil }
                let lines = results.compactMap { $0.topCandidates(1).first?.string }
                let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return joined.isEmpty ? nil : joined
            } catch {
                NSLog("❌ Pure OCR failed: \(error.localizedDescription)")
                return nil
            }
        }.value

        guard let text = extracted, !text.isEmpty else {
            showToast("未在图片中识别到文字", isError: true)
            return
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        let compactLen = text.filter { !$0.isWhitespace && !$0.isNewline }.count
        showToast("已提取 \(compactLen) 字并复制到剪贴板")
    }

    // MARK: - 7. Image Compression, Format Conversion & PDF Export

    func convertImage(
        url: URL,
        preset: ImageExportPreset,
        saveToDesktop: Bool = false,
        addToScreenshots: Bool = true
    ) async {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "正在处理图片…"
        defer {
            isBusy = false
            busyLabel = ""
        }

        let originalBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

        let encodedData: Data? = await Task.detached(priority: .userInitiated) {
            Self.transcodeImage(url: url, preset: preset)
        }.value

        guard let outData = encodedData, !outData.isEmpty else {
            showToast("图片转换失败", isError: true)
            return
        }

        let stem = url.deletingPathExtension().lastPathComponent
        let outName = "\(stem)_\(preset.suffix).\(preset.fileExtension)"

        let sizeNote: String
        if originalBytes > 0 && outData.count < originalBytes {
            let pct = Int(round(Double(originalBytes - outData.count) / Double(originalBytes) * 100.0))
            sizeNote = "\(Self.formatBytes(originalBytes)) → \(Self.formatBytes(outData.count))（省 \(pct)%）"
        } else {
            sizeNote = "\(Self.formatBytes(outData.count))"
        }

        if saveToDesktop {
            if let savedPath = await XPCHelperClient.shared.saveFileNearSource(sourcePath: url.path, fileName: outName, data: outData) {
                let savedDir = URL(fileURLWithPath: savedPath).deletingLastPathComponent().standardizedFileURL.path
                let srcDir = url.deletingLastPathComponent().standardizedFileURL.path
                let locationNote = (savedDir == srcDir) ? "已存至原目录" : "已存至桌面"
                showToast(
                    "\(locationNote)：\(sizeNote)",
                    actionTitle: "访达查看",
                    actionURL: URL(fileURLWithPath: savedPath)
                )
            } else {
                showToast("保存图片失败", isError: true)
            }
            return
        }

        if addToScreenshots {
            _ = await ScreenshotManager.shared.addProcessedImage(data: outData, suggestedFileName: outName)
        }
        // Also copy converted image to clipboard
        let pb = NSPasteboard.general
        pb.clearContents()
        if let nsImage = NSImage(data: outData) {
            pb.writeObjects([nsImage])
        }
        showToast("已转为 \(preset.fileExtension.uppercased())（\(sizeNote)）")
    }

    func exportImagesToPDF(urls: [URL], suggestedTitle: String? = nil) async {
        guard !isBusy, !urls.isEmpty else { return }
        isBusy = true
        busyLabel = "正在生成 PDF…"
        defer {
            isBusy = false
            busyLabel = ""
        }

        let pdfData: Data? = await Task.detached(priority: .userInitiated) {
            let doc = PDFDocument()
            var pageIndex = 0
            for url in urls {
                guard let image = NSImage(contentsOf: url),
                      let page = PDFPage(image: image) else {
                    continue
                }
                doc.insert(page, at: pageIndex)
                pageIndex += 1
            }
            guard pageIndex > 0 else { return nil }
            return doc.dataRepresentation()
        }.value

        guard let data = pdfData, !data.isEmpty else {
            showToast("生成 PDF 失败", isError: true)
            return
        }

        let fileName: String
        if let title = suggestedTitle, !title.isEmpty {
            fileName = title.hasSuffix(".pdf") ? title : "\(title).pdf"
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            fileName = "截图合集_\(formatter.string(from: Date())).pdf"
        }

        let firstPath = urls.first?.path ?? ""
        if let savedPath = await XPCHelperClient.shared.saveFileNearSource(sourcePath: firstPath, fileName: fileName, data: data) {
            let savedDir = URL(fileURLWithPath: savedPath).deletingLastPathComponent().standardizedFileURL.path
            let srcDir = urls.first?.deletingLastPathComponent().standardizedFileURL.path ?? ""
            let locationNote = (!srcDir.isEmpty && savedDir == srcDir) ? "至原目录" : "至桌面"
            showToast(
                "已导出 \(urls.count) 页 PDF \(locationNote)（\(Self.formatBytes(data.count))）",
                actionTitle: "访达查看",
                actionURL: URL(fileURLWithPath: savedPath)
            )
        } else {
            showToast("保存 PDF 失败", isError: true)
        }
    }

    private nonisolated static func transcodeImage(url: URL, preset: ImageExportPreset) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let baseCG: CGImage?
        if let maxDim = preset.maxPixelDimension {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDim
            ]
            baseCG = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else {
            baseCG = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }

        guard var cgImage = baseCG else { return nil }

        // Flatten alpha channel onto solid white when exporting opaque JPEG
        if preset.requiresOpaqueBackground, hasAlphaChannel(cgImage) {
            if let flattened = flattenOntoWhite(cgImage) {
                cgImage = flattened
            }
        }

        return encodeCGImage(cgImage, utType: preset.utTypeIdentifier, quality: preset.quality)
    }

    private nonisolated static func hasAlphaChannel(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    private nonisolated static func flattenOntoWhite(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private nonisolated static func encodeCGImage(_ image: CGImage, utType: CFString, quality: CGFloat?) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, utType, 1, nil) else {
            return nil
        }
        var properties: [CFString: Any] = [:]
        if let q = quality {
            properties[kCGImageDestinationLossyCompressionQuality] = q
        }
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : (properties as CFDictionary))
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private nonisolated static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.0f KB", kb) }
        return String(format: "%.2f MB", kb / 1024.0)
    }

    // MARK: - 8A. QR Code & Barcode Recognition (Vision)

    func detectQRCode(from imageURL: URL) async {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = "正在扫描二维码…"
        defer {
            isBusy = false
            busyLabel = ""
        }

        let payloads: [String] = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return []
            }
            let request = VNDetectBarcodesRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
                let values = (request.results ?? [])
                    .compactMap { $0.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                var seen = Set<String>()
                return values.filter { seen.insert($0).inserted }
            } catch {
                NSLog("❌ QR detect failed: \(error.localizedDescription)")
                return []
            }
        }.value

        guard let first = payloads.first else {
            showToast("未在图片中检测到二维码", isError: true)
            return
        }

        let joined = payloads.joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(joined, forType: .string)

        let lower = first.lowercased()
        if (lower.hasPrefix("http://") || lower.hasPrefix("https://")), let url = URL(string: first) {
            showToast("已识别二维码链接并复制", actionTitle: "打开链接", actionURL: url)
        } else {
            let preview = first.count > 24 ? String(first.prefix(24)) + "…" : first
            showToast("已识别并复制：\(preview)")
        }
    }

    // MARK: - 8B. Text / Link -> Floating High-Res QR Code Popup

    func showQRCodeForCurrentClipboard() {
        guard let str = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !str.isEmpty else {
            showToast("剪贴板里没有文字或链接", isError: true)
            return
        }
        showQRCodePopup(for: str)
    }

    func showQRCodePopup(for text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("内容为空，无法生成二维码", isError: true)
            return
        }
        guard let qrImage = Self.generateQRCodeImage(from: trimmed) else {
            showToast("文本过长，无法生成二维码", isError: true)
            return
        }

        qrPopupController?.close()
        let controller = QRCodePopupController(qrImage: qrImage, text: trimmed) { [weak self] in
            self?.qrPopupController = nil
        }
        qrPopupController = controller
        controller.show()
    }

    func closeQRPopup() {
        qrPopupController?.close()
        qrPopupController = nil
    }

    // MARK: - Unified Native Tools Menu (Screenshots & Clipboard Images)

    func presentImageToolsMenu(
        for imageURL: URL,
        isScreenshot: Bool,
        onTranslate: (() -> Void)? = nil,
        onSaveOriginalToDesktop: (() -> Void)? = nil,
        onRevealInFinder: (() -> Void)? = nil
    ) {
        let target = ClosureMenuTarget()
        activeMenuTarget = target

        let menu = NSMenu()
        menu.addItem(target.item("一键抠图（去背景）") {
            Task { @MainActor in
                await ImageToolsManager.shared.removeBackground(from: imageURL, addToScreenshots: true)
            }
        })
        menu.addItem(target.item("识别二维码") {
            Task { @MainActor in
                await ImageToolsManager.shared.detectQRCode(from: imageURL)
            }
        })
        if let onTranslate {
            menu.addItem(target.item("识图翻译", action: onTranslate))
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(target.item("智能压缩为 JPG（减体积）") {
            Task { @MainActor in
                await ImageToolsManager.shared.convertImage(
                    url: imageURL,
                    preset: .compressJPEG,
                    saveToDesktop: !isScreenshot,
                    addToScreenshots: isScreenshot
                )
            }
        })
        menu.addItem(target.item("深度压缩（省流小图）") {
            Task { @MainActor in
                await ImageToolsManager.shared.convertImage(
                    url: imageURL,
                    preset: .compactJPEG,
                    saveToDesktop: !isScreenshot,
                    addToScreenshots: isScreenshot
                )
            }
        })

        let destSuffix = isScreenshot ? "桌面" : "原目录"
        let convertSubmenu = NSMenu()
        convertSubmenu.addItem(target.item("压缩为 JPG 并存至\(destSuffix)") {
            Task { @MainActor in
                await ImageToolsManager.shared.convertImage(url: imageURL, preset: .compressJPEG, saveToDesktop: true, addToScreenshots: false)
            }
        })
        convertSubmenu.addItem(target.item("转为 HEIC 并存至\(destSuffix)") {
            Task { @MainActor in
                await ImageToolsManager.shared.convertImage(url: imageURL, preset: .heic, saveToDesktop: true, addToScreenshots: false)
            }
        })
        convertSubmenu.addItem(target.item("转为 PNG 并存至\(destSuffix)") {
            Task { @MainActor in
                await ImageToolsManager.shared.convertImage(url: imageURL, preset: .png, saveToDesktop: true, addToScreenshots: false)
            }
        })
        let convertRoot = NSMenuItem(title: "转换格式并存至\(destSuffix)", action: nil, keyEquivalent: "")
        convertRoot.submenu = convertSubmenu
        menu.addItem(convertRoot)

        menu.addItem(target.item("导出单页 PDF 到\(destSuffix)") {
            let stem = imageURL.deletingPathExtension().lastPathComponent
            Task { @MainActor in
                await ImageToolsManager.shared.exportImagesToPDF(urls: [imageURL], suggestedTitle: stem)
            }
        })

        if onSaveOriginalToDesktop != nil || onRevealInFinder != nil {
            menu.addItem(NSMenuItem.separator())
            if let onSaveOriginalToDesktop {
                menu.addItem(target.item("保存原图到桌面", action: onSaveOriginalToDesktop))
            }
            if let onRevealInFinder {
                menu.addItem(target.item("在访达中显示", action: onRevealInFinder))
            }
        }

        SharingStateManager.shared.beginInteraction()
        _ = menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        SharingStateManager.shared.endInteraction()
    }

    static func generateQRCodeImage(from string: String) -> NSImage? {
        guard let data = string.data(using: .utf8), data.count <= 2200 else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scale = CGAffineTransform(scaleX: 12, y: 12)
        let scaled = outputImage.transformed(by: scale)

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }

        // Add clean white quiet-zone border so phones scan instantly in dark UI
        let qrWidth = cgImage.width
        let qrHeight = cgImage.height
        let margin = max(24, qrWidth / 10)
        let totalW = qrWidth + margin * 2
        let totalH = qrHeight + margin * 2

        let finalImage = NSImage(size: NSSize(width: totalW, height: totalH))
        finalImage.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: margin, y: margin, width: qrWidth, height: qrHeight))
        }
        finalImage.unlockFocus()
        return finalImage
    }
}

// MARK: - Floating QR Code Popup Window

@MainActor
private final class QRCodePopupController {
    private let panel: QRPopupPanel
    private let onClose: () -> Void
    private var isClosed: Bool = false

    init(qrImage: NSImage, text: String, onClose: @escaping () -> Void) {
        self.onClose = onClose

        let size = NSSize(width: 276, height: 344)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: round(vf.midX - size.width / 2),
            y: round(vf.midY - size.height / 2 + 40)
        )

        let panel = QRPopupPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel

        let rootView = QRCodePopupView(
            qrImage: qrImage,
            text: text,
            onCopyImage: {
                let pb = NSPasteboard.general
                pb.clearContents()
                if let tiff = qrImage.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    pb.setData(png, forType: .png)
                }
                pb.writeObjects([qrImage])
            },
            onClose: { [weak self] in
                self?.close()
            }
        )

        panel.onEscape = { [weak self] in
            self?.close()
        }
        panel.contentView = NSHostingView(rootView: rootView)
    }

    func show() {
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        panel.orderOut(nil)
        panel.close()
        onClose()
    }
}

private final class QRPopupPanel: NSPanel {
    var onEscape: (() -> Void)?

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "w") {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

private struct QRCodePopupView: View {
    let qrImage: NSImage
    let text: String
    let onCopyImage: () -> Void
    let onClose: () -> Void

    @State private var copied: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.effectiveAccent)
                    Text("手机扫码查看")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.gray)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("关闭 (Esc)")
            }

            Image(nsImage: qrImage)
                .interpolation(.none)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 214, height: 214)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture(count: 2) {
                    onClose()
                }

            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(.gray)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            HStack(spacing: 8) {
                Button {
                    onCopyImage()
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1000))
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(copied ? "已复制二维码" : "复制二维码")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(copied ? .green : .white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Text("关闭")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: 276, height: 344)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.black.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
        )
        .preferredColorScheme(.dark)
    }
}

// MARK: - Inline Top-Bar Toast Pill (Shared by Screenshots & Clipboard)

struct ImageToolStatusPill: View {
    @ObservedObject var tools = ImageToolsManager.shared

    var body: some View {
        if tools.isBusy {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text(tools.busyLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.white.opacity(0.11)))
        } else if let toast = tools.toast {
            HStack(spacing: 5) {
                Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(toast.isError ? .orange : .green)

                Text(toast.message)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let actionTitle = toast.actionTitle, toast.actionURL != nil {
                    Button {
                        tools.openToastAction()
                    } label: {
                        Text(actionTitle)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.effectiveAccent))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule()
                    .fill((toast.isError ? Color.orange : Color.green).opacity(0.16))
                    .overlay(
                        Capsule().strokeBorder((toast.isError ? Color.orange : Color.green).opacity(0.35), lineWidth: 0.7)
                    )
            )
            .transition(.opacity)
        }
    }
}

private final class ClosureMenuTarget: NSObject {
    private var handlers: [Int: () -> Void] = [:]
    private var nextTag: Int = 1

    func item(_ title: String, action: @escaping () -> Void) -> NSMenuItem {
        let tag = nextTag
        nextTag += 1
        handlers[tag] = action
        let menuItem = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
        menuItem.target = self
        menuItem.tag = tag
        return menuItem
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        handlers[sender.tag]?()
    }
}

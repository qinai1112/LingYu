//
//  PinnedImageManager.swift
//  boringNotch
//
//  Floating always-on-top image pins (Snipaste-style): drag anywhere to move,
//  scroll wheel to zoom, Option + scroll wheel to adjust opacity, double-click or Esc to close.
//

import AppKit
import Combine
import Foundation
import QuartzCore
import SwiftUI

@MainActor
final class PinnedImageManager: ObservableObject {
    static let shared = PinnedImageManager()

    @Published private(set) var pinnedCount: Int = 0

    private var controllers: [UUID: PinnedImageWindowController] = [:]
    private var cascadeStep: Int = 0

    private init() {}

    func pin(imageURL: URL) {
        guard let image = NSImage(contentsOf: imageURL) else {
            NSLog("⚠️ PinnedImageManager: failed to load image at \(imageURL.path)")
            return
        }
        pin(image: image, sourceURL: imageURL)
    }

    func pin(image: NSImage, sourceURL: URL? = nil) {
        let id = UUID()
        let offsetIndex = cascadeStep % 6
        cascadeStep += 1

        let controller = PinnedImageWindowController(
            id: id,
            image: image,
            sourceURL: sourceURL,
            cascadeIndex: offsetIndex,
            onClose: { [weak self] closedID in
                self?.removeController(id: closedID)
            },
            onCloseAll: { [weak self] in
                self?.closeAll()
            }
        )
        controllers[id] = controller
        pinnedCount = controllers.count
        controller.show()
    }

    func closeAll() {
        let all = Array(controllers.values)
        controllers.removeAll()
        pinnedCount = 0
        cascadeStep = 0
        for controller in all {
            controller.closeSilently()
        }
    }

    func refreshImageIfMatching(url: URL, newImage: NSImage) {
        let targetPath = url.standardizedFileURL.path
        for controller in controllers.values {
            controller.refreshImageIfMatching(path: targetPath, newImage: newImage)
        }
    }

    private func removeController(id: UUID) {
        controllers.removeValue(forKey: id)
        pinnedCount = controllers.count
        if controllers.isEmpty {
            cascadeStep = 0
        }
    }
}

// MARK: - Window Controller

@MainActor
private final class PinnedImageWindowController: NSObject {
    let id: UUID
    private let panel: PinnedImagePanel
    private let contentView: PinnedImageContentView
    private let onClose: (UUID) -> Void
    private var isClosed: Bool = false

    init(
        id: UUID,
        image: NSImage,
        sourceURL: URL?,
        cascadeIndex: Int,
        onClose: @escaping (UUID) -> Void,
        onCloseAll: @escaping () -> Void
    ) {
        self.id = id
        self.onClose = onClose

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let backingScale = screen?.backingScaleFactor ?? 2.0

        // Compute logical 1:1 point size cleanly from pixel dimensions if available
        let baseSize = Self.logicalImageSize(for: image, backingScale: backingScale)
        let maxW = visibleFrame.width * 0.62
        let maxH = visibleFrame.height * 0.62
        let fitRatio = min(1.0, min(maxW / max(baseSize.width, 1), maxH / max(baseSize.height, 1)))
        let initialSize = NSSize(
            width: max(110, round(baseSize.width * fitRatio)),
            height: max(80, round(baseSize.height * fitRatio))
        )

        let stepOffset = CGFloat(cascadeIndex) * 26
        let origin = NSPoint(
            x: round(visibleFrame.midX - initialSize.width / 2 + stepOffset),
            y: round(visibleFrame.midY - initialSize.height / 2 - stepOffset)
        )
        let initialRect = NSRect(origin: origin, size: initialSize)

        let panel = PinnedImagePanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel

        let view = PinnedImageContentView(
            frame: NSRect(origin: .zero, size: initialSize),
            image: image,
            sourceURL: sourceURL,
            baseSize: baseSize,
            initialScale: fitRatio
        )
        self.contentView = view
        super.init()

        view.onRequestClose = { [weak self] in
            self?.close()
        }
        view.onRequestCloseAll = onCloseAll
        panel.onEscape = { [weak self] in
            self?.close()
        }
        panel.onCopyShortcut = { [weak self] in
            self?.contentView.copyImageToPasteboard()
        }
        panel.onResetScaleShortcut = { [weak self] in
            self?.contentView.resetScale()
        }

        panel.contentView = view
    }

    func show() {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        panel.orderOut(nil)
        panel.close()
        onClose(id)
    }

    func closeSilently() {
        guard !isClosed else { return }
        isClosed = true
        panel.orderOut(nil)
        panel.close()
    }

    func refreshImageIfMatching(path: String, newImage: NSImage) {
        contentView.refreshImageIfMatching(path: path, newImage: newImage)
    }

    private static func logicalImageSize(for image: NSImage, backingScale: CGFloat) -> NSSize {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            let divisor = max(backingScale, 1.0)
            return NSSize(
                width: CGFloat(rep.pixelsWide) / divisor,
                height: CGFloat(rep.pixelsHigh) / divisor
            )
        }
        if image.size.width > 0 && image.size.height > 0 {
            return image.size
        }
        return NSSize(width: 480, height: 320)
    }
}

// MARK: - Floating Borderless Panel

private final class PinnedImagePanel: NSPanel {
    var onEscape: (() -> Void)?
    var onCopyShortcut: (() -> Void)?
    var onResetScaleShortcut: (() -> Void)?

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
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        if event.modifierFlags.contains(.command),
           let chars = event.charactersIgnoringModifiers?.lowercased() {
            if chars == "c" {
                onCopyShortcut?()
                return
            }
            if chars == "0" {
                onResetScaleShortcut?()
                return
            }
            if chars == "w" {
                onEscape?()
                return
            }
        }
        super.keyDown(with: event)
    }
}

// MARK: - AppKit Interactive Pin View

private final class PinnedImageContentView: NSView {
    private var image: NSImage
    private let sourceURL: URL?
    private let baseSize: NSSize
    private var currentScale: CGFloat
    private var currentOpacity: CGFloat = 1.0

    var onRequestClose: (() -> Void)?
    var onRequestCloseAll: (() -> Void)?

    private let imageView = NSImageView()
    private let toolbarContainer = NSView()
    private let hudLabel = NSTextField(labelWithString: "")
    private var hudHideWorkItem: DispatchWorkItem?
    private var trackingArea: NSTrackingArea?

    init(frame frameRect: NSRect, image: NSImage, sourceURL: URL?, baseSize: NSSize, initialScale: CGFloat) {
        self.image = image
        self.sourceURL = sourceURL
        self.baseSize = baseSize
        self.currentScale = initialScale
        super.init(frame: frameRect)
        setupLayersAndSubviews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayersAndSubviews() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor

        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        setupHoverToolbar()
        setupHUDLabel()
    }

    private func setupHoverToolbar() {
        toolbarContainer.wantsLayer = true
        toolbarContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        toolbarContainer.layer?.cornerRadius = 12
        toolbarContainer.layer?.borderWidth = 0.75
        toolbarContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        toolbarContainer.translatesAutoresizingMaskIntoConstraints = false
        toolbarContainer.alphaValue = 0

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbarContainer.addSubview(stack)

        let resetBtn = makeToolbarButton(symbol: "arrow.up.left.and.arrow.down.right", tooltip: "还原 1:1 大小", action: #selector(handleResetScale))
        let copyBtn = makeToolbarButton(symbol: "doc.on.doc", tooltip: "复制图片 (⌘C)", action: #selector(handleCopy))
        let closeBtn = makeToolbarButton(symbol: "xmark", tooltip: "关闭贴图（也可双击或按 Esc）", action: #selector(handleClose))

        stack.addArrangedSubview(resetBtn)
        stack.addArrangedSubview(copyBtn)
        stack.addArrangedSubview(closeBtn)

        addSubview(toolbarContainer)

        NSLayoutConstraint.activate([
            toolbarContainer.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            toolbarContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            toolbarContainer.heightAnchor.constraint(equalToConstant: 24),

            stack.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: toolbarContainer.centerYAnchor)
        ])
    }

    private func makeToolbarButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .inline
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
            let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            button.image = img.withSymbolConfiguration(config)
        }
        button.contentTintColor = .white
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 20),
            button.heightAnchor.constraint(equalToConstant: 20)
        ])
        return button
    }

    private func setupHUDLabel() {
        hudLabel.wantsLayer = true
        hudLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        hudLabel.textColor = .white
        hudLabel.alignment = .center
        hudLabel.drawsBackground = false
        hudLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        hudLabel.layer?.cornerRadius = 8
        hudLabel.translatesAutoresizingMaskIntoConstraints = false
        hudLabel.alphaValue = 0
        addSubview(hudLabel)

        NSLayoutConstraint.activate([
            hudLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            hudLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            hudLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 48),
            hudLabel.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            toolbarContainer.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            toolbarContainer.animator().alphaValue = 0
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onRequestClose?()
            return
        }
        window?.makeKey()
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.004 : event.scrollingDeltaY * 0.035
        guard abs(delta) > 0.0001 else { return }

        if event.modifierFlags.contains(.option) {
            currentOpacity = max(0.25, min(1.0, currentOpacity + delta))
            window?.alphaValue = currentOpacity
            showHUD("透明 \(Int(round(currentOpacity * 100)))%")
            return
        }

        applyScale(currentScale * (1.0 + delta))
    }

    private func applyScale(_ targetScale: CGFloat) {
        guard let window else { return }
        let clamped = max(0.2, min(4.0, targetScale))
        var newWidth = round(baseSize.width * clamped)
        var newHeight = round(baseSize.height * clamped)

        let minDim: CGFloat = 90
        if newWidth < minDim && newHeight < minDim {
            let ratio = minDim / max(min(newWidth, newHeight), 1)
            newWidth = round(newWidth * ratio)
            newHeight = round(newHeight * ratio)
        }

        let oldFrame = window.frame
        let newOrigin = NSPoint(
            x: round(oldFrame.midX - newWidth / 2),
            y: round(oldFrame.midY - newHeight / 2)
        )
        currentScale = newWidth / max(baseSize.width, 1)
        window.setFrame(NSRect(origin: newOrigin, size: NSSize(width: newWidth, height: newHeight)), display: true)
        showHUD("\(Int(round(currentScale * 100)))%")
    }

    func resetScale() {
        applyScale(1.0)
    }

    func refreshImageIfMatching(path: String, newImage: NSImage) {
        guard let src = sourceURL, src.standardizedFileURL.path == path else { return }
        image = newImage
        imageView.image = newImage
        showHUD("已更新标注")
    }

    func copyImageToPasteboard() {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
        }
        pb.writeObjects([image])
        showHUD("已复制")
    }

    private func showHUD(_ text: String) {
        hudLabel.stringValue = " \(text) "
        hudHideWorkItem?.cancel()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            hudLabel.animator().alphaValue = 1
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                self.hudLabel.animator().alphaValue = 0
            }
        }
        hudHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(makeMenuItem("复制图片", action: #selector(handleCopy)))
        menu.addItem(makeMenuItem("还原原始大小 (100%)", action: #selector(handleResetScale)))

        if sourceURL != nil {
            menu.addItem(makeMenuItem("标注 / 打码", action: #selector(handleAnnotate)))
            menu.addItem(makeMenuItem("提取文字（OCR 复制）", action: #selector(handleExtractText)))
            menu.addItem(makeMenuItem("识图翻译", action: #selector(handleOCRTranslate)))
            menu.addItem(makeMenuItem("一键抠图（去背景）", action: #selector(handleRemoveBackground)))
            menu.addItem(makeMenuItem("识别二维码", action: #selector(handleDetectQR)))
        }

        menu.addItem(NSMenuItem.separator())
        let opacityMenu = NSMenu()
        for pct in [100, 80, 60, 40] {
            let item = makeMenuItem("\(pct)%", action: #selector(handleSelectOpacity(_:)))
            item.tag = pct
            item.state = Int(round(currentOpacity * 100)) == pct ? .on : .off
            opacityMenu.addItem(item)
        }
        let opacityRoot = NSMenuItem(title: "透明度（⌥+滚轮可微调）", action: nil, keyEquivalent: "")
        opacityRoot.submenu = opacityMenu
        menu.addItem(opacityRoot)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeMenuItem("关闭此贴图（双击）", action: #selector(handleClose)))
        if PinnedImageManager.shared.pinnedCount > 1 {
            menu.addItem(makeMenuItem("关闭全部贴图", action: #selector(handleCloseAll)))
        }

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func makeMenuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func handleCopy() { copyImageToPasteboard() }
    @objc private func handleResetScale() { resetScale() }
    @objc private func handleClose() { onRequestClose?() }
    @objc private func handleCloseAll() { onRequestCloseAll?() }

    @objc private func handleSelectOpacity(_ sender: NSMenuItem) {
        currentOpacity = CGFloat(sender.tag) / 100.0
        window?.alphaValue = currentOpacity
        showHUD("透明 \(sender.tag)%")
    }

    @objc private func handleAnnotate() {
        guard let url = sourceURL else { return }
        ScreenshotAnnotationManager.shared.openAnnotator(for: url)
    }

    @objc private func handleExtractText() {
        guard let url = sourceURL else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.extractTextOnly(from: url)
        }
    }

    @objc private func handleRemoveBackground() {
        guard let url = sourceURL else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.removeBackground(from: url, addToScreenshots: true)
        }
    }

    @objc private func handleDetectQR() {
        guard let url = sourceURL else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.detectQRCode(from: url)
        }
    }

    @objc private func handleOCRTranslate() {
        guard let url = sourceURL else { return }
        Task { @MainActor in
            NotificationCenter.default.post(name: .openNotchForTranslation, object: nil)
            await TranslationManager.shared.recognizeAndTranslateImage(url: url)
        }
    }
}

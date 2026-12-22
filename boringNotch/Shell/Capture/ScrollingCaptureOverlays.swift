import AppKit
import Combine
import CoreGraphics
import Defaults
import Foundation
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Live Session State & Control Bar UI

@MainActor
final class ScrollingCaptureSessionState: ObservableObject {
    @Published var isAutoScrolling: Bool = true
    @Published var isSaving: Bool = false
    @Published var stitchedPixelHeight: Int = 0
    @Published var frameCount: Int = 0
    @Published var statusText: String = "准备采帧…"
    @Published var previewImage: NSImage? = nil
    @Published var stickyHint: String = ""
}

struct ScrollingCaptureControlBarView: View {
    @ObservedObject var state: ScrollingCaptureSessionState
    let onToggleAuto: () -> Void
    let onFinish: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleAuto) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(state.isAutoScrolling ? Color.cyan : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(state.isAutoScrolling ? "自动滚动" : "手动滚动")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(state.isAutoScrolling ? Color.cyan.opacity(0.24) : Color.orange.opacity(0.24)))
                .overlay(Capsule().strokeBorder((state.isAutoScrolling ? Color.cyan : Color.orange).opacity(0.55), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(state.isSaving)

            VStack(alignment: .leading, spacing: 1) {
                Text("已拼 \(state.stitchedPixelHeight) px · \(state.frameCount) 帧")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                Text(state.stickyHint.isEmpty ? state.statusText : "\(state.statusText) · \(state.stickyHint)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)
            }
            .frame(minWidth: 132, alignment: .leading)

            Button(action: onFinish) {
                HStack(spacing: 4) {
                    if state.isSaving {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                    }
                    Text(state.isSaving ? "保存中" : "完成保存")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color(red: 0.22, green: 0.84, blue: 0.56)))
            }
            .buttonStyle(.plain)
            .disabled(state.isSaving || state.frameCount == 0)

            Button(action: onCancel) {
                Text("取消")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .disabled(state.isSaving)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            Capsule(style: .continuous)
                .fill(Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.94))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.55), radius: 10, x: 0, y: 4)
        )
        .padding(8)
    }
}

struct ScrollingPreviewStripView: View {
    @ObservedObject var state: ScrollingCaptureSessionState

    var body: some View {
        VStack(spacing: 4) {
            Text("实时拼接")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.85))

            if let img = state.previewImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.cyan.opacity(0.45), lineWidth: 0.8)
                    )
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 88, height: 110)
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(red: 0.07, green: 0.08, blue: 0.12).opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.5), radius: 8, x: 0, y: 3)
        )
        .padding(6)
    }
}

// MARK: - Non-Activating Panels & Region Picker

final class ScrollingKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class ScrollingNonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class ScrollingBorderFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 4, yRadius: 4)
        path.lineWidth = 2.5
        NSColor.systemCyan.withAlphaComponent(0.92).setStroke()
        path.stroke()
    }
}

final class ScrollingRegionPickerView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private let backingScale: CGFloat
    private let onComplete: (CGRect?) -> Void
    private var dragOrigin: CGPoint?
    private var selectionRect: CGRect = .zero

    init(frame: NSRect, backingScale: CGFloat, onComplete: @escaping (CGRect?) -> Void) {
        self.backingScale = backingScale
        self.onComplete = onComplete
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onComplete(nil)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onComplete(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragOrigin = p
        selectionRect = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let p = convert(event.locationInWindow, from: nil)
        selectionRect = CGRect(
            x: min(origin.x, p.x),
            y: min(origin.y, p.y),
            width: abs(p.x - origin.x),
            height: abs(p.y - origin.y)
        ).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
        if selectionRect.width >= 60 && selectionRect.height >= 80 {
            onComplete(selectionRect)
        } else {
            onComplete(nil)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        let full = CGMutablePath()
        full.addRect(bounds)
        if selectionRect.width >= 4 && selectionRect.height >= 4 {
            full.addRect(selectionRect)
            ctx.addPath(full)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.36).cgColor)
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        if selectionRect.width < 12 || selectionRect.height < 12 {
            drawPill(
                text: "拖拽框选长截图区域 · 松手自动滚动拼接（右键或 Esc 取消）",
                center: CGPoint(x: bounds.midX, y: bounds.midY)
            )
            return
        }

        let border = NSBezierPath(rect: selectionRect)
        border.lineWidth = 2.0
        NSColor.systemCyan.withAlphaComponent(0.95).setStroke()
        border.stroke()

        let pxW = Int(round(selectionRect.width * backingScale))
        let pxH = Int(round(selectionRect.height * backingScale))
        drawPill(
            text: "\(pxW) × \(pxH) px · 松手开始长截图",
            center: CGPoint(x: max(110, min(bounds.width - 110, selectionRect.midX)), y: max(22, selectionRect.minY - 22))
        )
    }

    private func drawPill(text: String, center: CGPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let rect = CGRect(
            x: center.x - size.width / 2 - 14,
            y: center.y - size.height / 2 - 7,
            width: size.width + 28,
            height: size.height + 14
        )
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        (text as NSString).draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + 7), withAttributes: attrs)
    }
}

//
//  ScrollingCaptureManager.swift
//  boringNotch
//
//  Dual-mode (Auto-Scroll + Seamless Manual Handover) Scrolling Screenshot with
//  automatic sticky header/footer anti-ghosting, row-fingerprint + 2D RGB SAD stitching,
//  live side preview strip, and direct ingestion into ScreenshotManager gallery & clipboard.
//

import AppKit
import Combine
import CoreGraphics
import Defaults
import Foundation
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Anti-Ghosting Pixel Stitching Engine

private enum StitchStepOutcome {
    case initialFrame
    case stitched(addedRows: Int)
    case identical
    case misaligned
    case reachedLimit
}

private struct StitchRowSignature {
    var buckets: (Float, Float, Float, Float, Float, Float, Float, Float)
    var gradEnergy: Float
}

private final class ScrollingImageStitcher: @unchecked Sendable {
    static let maxOutputHeight: Int = 25_000

    private(set) var width: Int = 0
    private(set) var frameHeight: Int = 0
    private(set) var stickyTop: Int = 0
    private(set) var stickyBottom: Int = 0
    private(set) var totalBodyHeight: Int = 0
    private(set) var frameCount: Int = 0
    private(set) var unchangedStreak: Int = 0

    private var stickyAnalyzed: Bool = false
    private var strips: [(height: Int, rgba: [UInt8])] = []
    private var lastFullFrameRGBA: [UInt8] = []
    private var lastBodyRGBA: [UInt8] = []
    private var lastBodySignatures: [StitchRowSignature] = []
    private var xStart: Int = 0
    private var xEnd: Int = 0

    var estimatedOutputHeight: Int {
        totalBodyHeight + (stickyAnalyzed ? stickyBottom : 0)
    }

    func appendFrame(_ cgImage: CGImage) -> StitchStepOutcome {
        guard let (rgba, w, h) = Self.extractRGBA8(cgImage), w >= 32, h >= 32 else {
            return .misaligned
        }

        if frameCount == 0 {
            width = w
            frameHeight = h
            xStart = max(0, Int(Double(w) * 0.06))
            xEnd = min(w, Int(Double(w) * 0.92))
            if xEnd - xStart < 24 {
                xStart = 0
                xEnd = w
            }
            lastFullFrameRGBA = rgba
            strips = [(h, rgba)]
            totalBodyHeight = h
            frameCount = 1
            unchangedStreak = 0
            return .initialFrame
        }

        guard w == width, h == frameHeight else {
            return .misaligned
        }

        // 1. Frame identity check (bottom detection)
        let wholeDiff = Self.gridMeanDiff(
            a: lastFullFrameRGBA,
            b: rgba,
            width: w,
            height: h,
            xStart: xStart,
            xEnd: xEnd,
            yStart: max(0, Int(Double(h) * 0.10)),
            yEnd: min(h, Int(Double(h) * 0.90))
        )
        if wholeDiff < 1.25 {
            unchangedStreak += 1
            return .identical
        }
        unchangedStreak = 0

        // 2. Automatic sticky header / sticky footer detection on first real scroll transition
        if !stickyAnalyzed {
            detectStickyBars(frame0: lastFullFrameRGBA, frame1: rgba)
            stickyAnalyzed = true

            // Trim Frame 0's bottom sticky footer so intermediate frames never duplicate it
            if stickyBottom > 0 && strips.count == 1 {
                let keepH = frameHeight - stickyBottom
                if keepH > 0 {
                    let keepBytes = keepH * width * 4
                    strips[0] = (keepH, Array(strips[0].rgba[0..<keepBytes]))
                    totalBodyHeight = keepH
                }
            }

            let bodyH = frameHeight - stickyTop - stickyBottom
            lastBodyRGBA = Self.sliceRows(lastFullFrameRGBA, width: width, startRow: stickyTop, rowCount: bodyH)
            lastBodySignatures = Self.computeRowSignatures(lastBodyRGBA, width: width, height: bodyH, xStart: xStart, xEnd: xEnd)
        }

        let bodyH = frameHeight - stickyTop - stickyBottom
        guard bodyH >= 32 else { return .misaligned }

        let currBodyRGBA = Self.sliceRows(rgba, width: width, startRow: stickyTop, rowCount: bodyH)
        let currSigs = Self.computeRowSignatures(currBodyRGBA, width: width, height: bodyH, xStart: xStart, xEnd: xEnd)

        // 3. Coarse-to-fine overlap alignment (dy = scroll advance downward in pixels)
        let minOverlap = max(24, bodyH / 8)
        let minShift = 6
        let maxShift = bodyH - minOverlap
        guard maxShift >= minShift else { return .misaligned }

        // Coarse search via 8-bucket row signatures
        var candidates: [(dy: Int, score: Float)] = []
        candidates.reserveCapacity(8)

        for dy in minShift...maxShift {
            let ov = bodyH - dy
            let score = Self.coarseOverlapScore(prev: lastBodySignatures, curr: currSigs, dy: dy, overlap: ov)
            if candidates.count < 6 {
                candidates.append((dy, score))
                candidates.sort { $0.score < $1.score }
            } else if score < candidates[candidates.count - 1].score {
                // Keep diverse candidate offsets spaced >= 5px apart
                if let nearbyIdx = candidates.firstIndex(where: { abs($0.dy - dy) < 5 }) {
                    if score < candidates[nearbyIdx].score {
                        candidates[nearbyIdx] = (dy, score)
                        candidates.sort { $0.score < $1.score }
                    }
                } else {
                    candidates[candidates.count - 1] = (dy, score)
                    candidates.sort { $0.score < $1.score }
                }
            }
        }

        // Fine 2D RGB SAD verification around top coarse candidates
        var bestDy = -1
        var bestSAD: Float = .greatestFiniteMagnitude
        var tested = Set<Int>()

        for cand in candidates.prefix(4) {
            let lo = max(minShift, cand.dy - 2)
            let hi = min(maxShift, cand.dy + 2)
            for dy in lo...hi where !tested.contains(dy) {
                tested.insert(dy)
                let ov = bodyH - dy
                let sad = Self.fine2DSAD(
                    prev: lastBodyRGBA,
                    curr: currBodyRGBA,
                    width: width,
                    dy: dy,
                    overlap: ov,
                    xStart: xStart,
                    xEnd: xEnd
                )
                if sad < bestSAD {
                    bestSAD = sad
                    bestDy = dy
                }
            }
        }

        guard bestDy >= minShift else { return .misaligned }

        let overlapH = bodyH - bestDy
        let acceptThreshold: Float = (overlapH >= bodyH / 3) ? 19.5 : 14.5
        guard bestSAD <= acceptThreshold else {
            return .misaligned
        }

        // Enforce maximum total height safety guard
        let remainingAllowed = Self.maxOutputHeight - stickyBottom - totalBodyHeight
        if remainingAllowed <= 0 {
            return .reachedLimit
        }
        let rowsToAdd = min(bestDy, remainingAllowed)
        let srcStartRow = bodyH - bestDy
        let newSlice = Self.sliceRows(currBodyRGBA, width: width, startRow: srcStartRow, rowCount: rowsToAdd)
        strips.append((rowsToAdd, newSlice))
        totalBodyHeight += rowsToAdd
        frameCount += 1

        lastFullFrameRGBA = rgba
        lastBodyRGBA = currBodyRGBA
        lastBodySignatures = currSigs

        if totalBodyHeight + stickyBottom >= Self.maxOutputHeight {
            return .reachedLimit
        }
        return .stitched(addedRows: rowsToAdd)
    }

    func renderPreviewImage(targetWidth: Int = 92, maxHeight: Int = 340) -> NSImage? {
        guard width > 0, totalBodyHeight > 0 else { return nil }
        let totalH = totalBodyHeight
        let scale = Double(targetWidth) / Double(width)
        let scaledFullH = max(1, Int(round(Double(totalH) * scale)))
        let outH = min(maxHeight, scaledFullH)
        let outW = max(1, targetWidth)

        // Show the latest (bottom-most) portion of the stitched image so user sees live alignment
        let startSrcY: Double = scaledFullH > maxHeight
            ? Double(totalH) - (Double(maxHeight) / scale)
            : 0.0

        var outBytes = [UInt8](repeating: 255, count: outW * outH * 4)
        // Build cumulative strip start table for O(log N) lookup
        var starts: [Int] = []
        starts.reserveCapacity(strips.count)
        var acc = 0
        for s in strips {
            starts.append(acc)
            acc += s.height
        }

        for oy in 0..<outH {
            let sy = min(totalH - 1, max(0, Int(startSrcY + Double(oy) / scale)))
            // Binary search strip containing row sy
            var lo = 0
            var hi = starts.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) >> 1
                if starts[mid] <= sy { lo = mid } else { hi = mid - 1 }
            }
            let localRow = sy - starts[lo]
            let srcRGBA = strips[lo].rgba
            let srcRowOff = localRow * width * 4
            let dstRowOff = oy * outW * 4

            for ox in 0..<outW {
                let sx = min(width - 1, Int(Double(ox) / scale))
                let sIdx = srcRowOff + sx * 4
                let dIdx = dstRowOff + ox * 4
                outBytes[dIdx] = srcRGBA[sIdx]
                outBytes[dIdx + 1] = srcRGBA[sIdx + 1]
                outBytes[dIdx + 2] = srcRGBA[sIdx + 2]
                outBytes[dIdx + 3] = 255
            }
        }

        guard let cg = Self.makeCGImage(rgba: outBytes, width: outW, height: outH) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: outW, height: outH))
    }

    func renderFinalPNG() -> (data: Data, width: Int, height: Int)? {
        guard width > 0, totalBodyHeight > 0 else { return nil }
        let footerRows = (stickyAnalyzed && stickyBottom > 0 && lastFullFrameRGBA.count == width * frameHeight * 4)
            ? stickyBottom
            : 0
        let finalHeight = min(Self.maxOutputHeight, totalBodyHeight + footerRows)
        guard finalHeight > 0 else { return nil }

        let rowBytes = width * 4
        var finalRGBA = [UInt8](repeating: 255, count: finalHeight * rowBytes)
        var dstRow = 0

        for strip in strips {
            let copyRows = min(strip.height, finalHeight - dstRow)
            if copyRows <= 0 { break }
            let byteCount = copyRows * rowBytes
            finalRGBA.replaceSubrange((dstRow * rowBytes)..<(dstRow * rowBytes + byteCount), with: strip.rgba[0..<byteCount])
            dstRow += copyRows
        }

        if footerRows > 0 && dstRow < finalHeight {
            let copyRows = min(footerRows, finalHeight - dstRow)
            let srcStartRow = frameHeight - footerRows
            let srcStart = srcStartRow * rowBytes
            let byteCount = copyRows * rowBytes
            if srcStart >= 0 && srcStart + byteCount <= lastFullFrameRGBA.count {
                finalRGBA.replaceSubrange((dstRow * rowBytes)..<(dstRow * rowBytes + byteCount), with: lastFullFrameRGBA[srcStart..<(srcStart + byteCount)])
            }
        }

        guard let cg = Self.makeCGImage(rgba: finalRGBA, width: width, height: finalHeight) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return (mutableData as Data, width, finalHeight)
    }

    // MARK: - Helpers

    private func detectStickyBars(frame0: [UInt8], frame1: [UInt8]) {
        let maxTop = min(320, Int(Double(frameHeight) * 0.35))
        let maxBottom = min(240, Int(Double(frameHeight) * 0.25))

        var top = 0
        while top < maxTop {
            let diff = Self.rowMeanDiff(a: frame0, b: frame1, width: width, row: top, xStart: xStart, xEnd: xEnd)
            if diff < 2.6 {
                top += 1
            } else {
                break
            }
        }
        if top < 8 { top = 0 }

        var bottom = 0
        while bottom < maxBottom {
            let row = frameHeight - 1 - bottom
            let diff = Self.rowMeanDiff(a: frame0, b: frame1, width: width, row: row, xStart: xStart, xEnd: xEnd)
            if diff < 2.6 {
                bottom += 1
            } else {
                break
            }
        }
        if bottom < 8 { bottom = 0 }

        let remaining = frameHeight - top - bottom
        if remaining < max(48, frameHeight / 3) {
            stickyTop = 0
            stickyBottom = 0
        } else {
            stickyTop = top
            stickyBottom = bottom
        }
    }

    private static func extractRGBA8(_ image: CGImage) -> ([UInt8], Int, Int)? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok = bytes.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (bytes, w, h) : nil
    }

    private static func makeCGImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func sliceRows(_ rgba: [UInt8], width: Int, startRow: Int, rowCount: Int) -> [UInt8] {
        let rowBytes = width * 4
        let start = startRow * rowBytes
        let end = start + rowCount * rowBytes
        return Array(rgba[start..<end])
    }

    private static func rowMeanDiff(a: [UInt8], b: [UInt8], width: Int, row: Int, xStart: Int, xEnd: Int) -> Float {
        let cols = 40
        let span = max(1, xEnd - xStart)
        let rowOff = row * width * 4
        var sum: Int = 0
        for i in 0..<cols {
            let x = xStart + (i * span) / cols
            let idx = rowOff + x * 4
            sum += abs(Int(a[idx]) - Int(b[idx]))
            sum += abs(Int(a[idx + 1]) - Int(b[idx + 1]))
            sum += abs(Int(a[idx + 2]) - Int(b[idx + 2]))
        }
        return Float(sum) / Float(cols * 3)
    }

    private static func gridMeanDiff(a: [UInt8], b: [UInt8], width: Int, height: Int, xStart: Int, xEnd: Int, yStart: Int, yEnd: Int) -> Float {
        let rows = 20
        let cols = 20
        let ySpan = max(1, yEnd - yStart)
        let xSpan = max(1, xEnd - xStart)
        var sum: Int = 0
        for r in 0..<rows {
            let y = yStart + (r * ySpan) / rows
            let rowOff = y * width * 4
            for c in 0..<cols {
                let x = xStart + (c * xSpan) / cols
                let idx = rowOff + x * 4
                sum += abs(Int(a[idx]) - Int(b[idx]))
                sum += abs(Int(a[idx + 1]) - Int(b[idx + 1]))
                sum += abs(Int(a[idx + 2]) - Int(b[idx + 2]))
            }
        }
        return Float(sum) / Float(rows * cols * 3)
    }

    private static func computeRowSignatures(_ rgba: [UInt8], width: Int, height: Int, xStart: Int, xEnd: Int) -> [StitchRowSignature] {
        var sigs = [StitchRowSignature]()
        sigs.reserveCapacity(height)
        let span = max(8, xEnd - xStart)
        let samplesPerBucket = 6
        let totalSamples = 8 * samplesPerBucket

        for r in 0..<height {
            let rowOff = r * width * 4
            var bVals = [Float](repeating: 0, count: 8)
            var gradSum: Float = 0
            var prevLuma: Float = -1

            for b in 0..<8 {
                var acc: Float = 0
                for s in 0..<samplesPerBucket {
                    let sampleIdx = b * samplesPerBucket + s
                    let x = xStart + (sampleIdx * span) / totalSamples
                    let idx = rowOff + x * 4
                    let luma = 0.299 * Float(rgba[idx]) + 0.587 * Float(rgba[idx + 1]) + 0.114 * Float(rgba[idx + 2])
                    acc += luma
                    if prevLuma >= 0 {
                        gradSum += abs(luma - prevLuma)
                    }
                    prevLuma = luma
                }
                bVals[b] = acc / Float(samplesPerBucket)
            }

            sigs.append(StitchRowSignature(
                buckets: (bVals[0], bVals[1], bVals[2], bVals[3], bVals[4], bVals[5], bVals[6], bVals[7]),
                gradEnergy: gradSum / Float(max(1, totalSamples - 1))
            ))
        }
        return sigs
    }

    private static func coarseOverlapScore(prev: [StitchRowSignature], curr: [StitchRowSignature], dy: Int, overlap: Int) -> Float {
        let probes = min(24, overlap)
        var total: Float = 0
        for p in 0..<probes {
            let k = (p * overlap) / probes
            let a = prev[dy + k]
            let b = curr[k]
            let bd = abs(a.buckets.0 - b.buckets.0)
                + abs(a.buckets.1 - b.buckets.1)
                + abs(a.buckets.2 - b.buckets.2)
                + abs(a.buckets.3 - b.buckets.3)
                + abs(a.buckets.4 - b.buckets.4)
                + abs(a.buckets.5 - b.buckets.5)
                + abs(a.buckets.6 - b.buckets.6)
                + abs(a.buckets.7 - b.buckets.7)
            total += (bd / 8.0) + 0.45 * abs(a.gradEnergy - b.gradEnergy)
        }
        return total / Float(max(1, probes))
    }

    private static func fine2DSAD(prev: [UInt8], curr: [UInt8], width: Int, dy: Int, overlap: Int, xStart: Int, xEnd: Int) -> Float {
        let rows = min(28, overlap)
        let cols = 44
        let xSpan = max(1, xEnd - xStart)
        var sum: Int = 0
        for r in 0..<rows {
            let k = (r * overlap) / rows
            let prevRowOff = (dy + k) * width * 4
            let currRowOff = k * width * 4
            for c in 0..<cols {
                let x = xStart + (c * xSpan) / cols
                let pIdx = prevRowOff + x * 4
                let cIdx = currRowOff + x * 4
                sum += abs(Int(prev[pIdx]) - Int(curr[cIdx]))
                sum += abs(Int(prev[pIdx + 1]) - Int(curr[cIdx + 1]))
                sum += abs(Int(prev[pIdx + 2]) - Int(curr[cIdx + 2]))
            }
        }
        return Float(sum) / Float(max(1, rows * cols * 3))
    }
}

// MARK: - Live Session State & Control Bar UI

@MainActor
private final class ScrollingCaptureSessionState: ObservableObject {
    @Published var isAutoScrolling: Bool = true
    @Published var isSaving: Bool = false
    @Published var stitchedPixelHeight: Int = 0
    @Published var frameCount: Int = 0
    @Published var statusText: String = "准备采帧…"
    @Published var previewImage: NSImage? = nil
    @Published var stickyHint: String = ""
}

private struct ScrollingCaptureControlBarView: View {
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

private struct ScrollingPreviewStripView: View {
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

private final class ScrollingKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class ScrollingNonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ScrollingBorderFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 4, yRadius: 4)
        path.lineWidth = 2.5
        NSColor.systemCyan.withAlphaComponent(0.92).setStroke()
        path.stroke()
    }
}

private final class ScrollingRegionPickerView: NSView {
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

// MARK: - Main Scrolling Capture Manager

@MainActor
final class ScrollingCaptureManager: ObservableObject {
    static let shared = ScrollingCaptureManager()

    @Published private(set) var isActive: Bool = false

    private var pickerPanel: ScrollingKeyablePanel?
    private var borderPanel: ScrollingNonActivatingPanel?
    private var controlPanel: ScrollingNonActivatingPanel?
    private var previewPanel: ScrollingNonActivatingPanel?
    private var sessionState = ScrollingCaptureSessionState()
    private var captureTask: Task<Void, Never>?
    private var stitcher: ScrollingImageStitcher?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var anchorMouseAppKit: NSPoint = .zero
    private var hasAnchorMouse: Bool = false
    private var autoScrollDesired: Bool = true
    private var isFinishing: Bool = false

    private init() {}

    func toggleFromShortcut() {
        if isActive {
            if sessionState.frameCount > 0 && !isFinishing {
                finishAndSave()
            } else {
                cancelSession()
            }
        } else {
            startFlow()
        }
    }

    func startFlow() {
        guard !isActive else { return }

        if !CGPreflightScreenCaptureAccess() {
            let granted = CGRequestScreenCaptureAccess()
            if !granted {
                return
            }
        }

        isActive = true
        isFinishing = false
        NotificationCenter.default.post(name: .closeNotchForRecording, object: nil)

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, self.isActive else { return }
            self.presentRegionPicker()
        }
    }

    func cancelSession() {
        captureTask?.cancel()
        captureTask = nil
        teardownOverlays()
        stitcher = nil
        isFinishing = false
        isActive = false
    }

    func toggleAutoScroll() {
        guard !isFinishing else { return }
        autoScrollDesired.toggle()
        sessionState.isAutoScrolling = autoScrollDesired
        if autoScrollDesired {
            hasAnchorMouse = false
            sessionState.statusText = "继续自动滚动…"
        } else {
            sessionState.statusText = "手动滚动页面 · 滚完点完成"
        }
    }

    func finishAndSave() {
        guard isActive, !isFinishing else { return }
        isFinishing = true
        captureTask?.cancel()
        captureTask = nil
        sessionState.isSaving = true
        sessionState.statusText = "正在生成无损长图…"

        let activeStitcher = stitcher
        Task { @MainActor [weak self] in
            let rendered = await Task.detached(priority: .userInitiated) {
                activeStitcher?.renderFinalPNG()
            }.value
            guard let self else { return }
            self.teardownOverlays()
            self.stitcher = nil
            self.isFinishing = false
            self.isActive = false

            guard let rendered else { return }
            _ = await ScreenshotManager.shared.ingestGeneratedPNG(
                rendered.data,
                prefix: "长截图",
                alwaysCopyToClipboard: true
            )
        }
    }

    // MARK: - Step 1: Region Picker

    private func presentRegionPicker() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            cancelSession()
            return
        }

        let panel = ScrollingKeyablePanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = ScrollingRegionPickerView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            backingScale: screen.backingScaleFactor
        ) { [weak self] localFlippedRect in
            Task { @MainActor in
                guard let self else { return }
                self.pickerPanel?.orderOut(nil)
                self.pickerPanel?.close()
                self.pickerPanel = nil

                guard let rect = localFlippedRect else {
                    self.cancelSession()
                    return
                }
                self.beginScrollingCapture(on: screen, localFlippedRect: rect)
            }
        }
        panel.contentView = view
        pickerPanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Step 2: Live Stitching + Dual-Mode Scroll Loop

    private func beginScrollingCapture(on screen: NSScreen, localFlippedRect: CGRect) {
        let screenFrame = screen.frame
        let primaryHeight = NSScreen.screens.first(where: { abs($0.frame.origin.x) < 1 && abs($0.frame.origin.y) < 1 })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? screenFrame.height

        // Convert local flipped (top-left on screen) to AppKit global (bottom-left)
        let appKitRect = CGRect(
            x: screenFrame.origin.x + localFlippedRect.origin.x,
            y: screenFrame.maxY - localFlippedRect.maxY,
            width: localFlippedRect.width,
            height: localFlippedRect.height
        )

        // Quartz global center point for synthetic scroll wheel events
        let centerQuartzX = Double(appKitRect.midX)
        let centerQuartzY = Double(primaryHeight - appKitRect.midY)

        sessionState = ScrollingCaptureSessionState()
        stitcher = ScrollingImageStitcher()
        hasAnchorMouse = false
        autoScrollDesired = true

        showLiveOverlays(appKitSelection: appKitRect, on: screen)
        installKeyMonitors()

        captureTask = Task { [weak self] in
            guard let self else { return }

            // Resolve ScreenCaptureKit display & filter (excluding our own app so overlays never pollute frames!)
            guard let scContext = await self.buildScreenCaptureContext(for: screen, localFlippedRect: localFlippedRect) else {
                await MainActor.run {
                    self.sessionState.statusText = "无法获取屏幕捕获上下文"
                }
                try? await Task.sleep(for: .milliseconds(900))
                await MainActor.run { self.cancelSession() }
                return
            }

            let axReady = await XPCHelperClient.shared.isAccessibilityAuthorized()
            await MainActor.run {
                if !axReady {
                    self.autoScrollDesired = false
                    self.sessionState.isAutoScrolling = false
                    self.sessionState.statusText = "手动滚轮滚动 · 滚完点完成"
                } else {
                    self.autoScrollDesired = true
                    self.sessionState.isAutoScrolling = true
                    self.sessionState.statusText = "自动滚动中 · 动鼠标可切手动"
                }
            }

            // Small settle after picker closes
            try? await Task.sleep(for: .milliseconds(140))

            var sentInitialMove = false

            while !Task.isCancelled {
                // Capture current frame
                guard let cgImage = try? await SCScreenshotManager.captureImage(
                    contentFilter: scContext.filter,
                    configuration: scContext.config
                ) else {
                    try? await Task.sleep(for: .milliseconds(160))
                    continue
                }

                // Stitch on background thread
                guard let activeStitcher = await MainActor.run(body: { self.stitcher }) else { break }
                let stepResult: (outcome: StitchStepOutcome, totalH: Int, frames: Int, stickyTop: Int, stickyBottom: Int, streak: Int, preview: NSImage?) =
                    await Task.detached(priority: .userInitiated) {
                        let outcome = activeStitcher.appendFrame(cgImage)
                        let preview: NSImage?
                        switch outcome {
                        case .initialFrame, .stitched, .reachedLimit:
                            preview = activeStitcher.renderPreviewImage(targetWidth: 88, maxHeight: 310)
                        case .identical, .misaligned:
                            preview = nil
                        }
                        return (
                            outcome,
                            activeStitcher.estimatedOutputHeight,
                            activeStitcher.frameCount,
                            activeStitcher.stickyTop,
                            activeStitcher.stickyBottom,
                            activeStitcher.unchangedStreak,
                            preview
                        )
                    }.value

                guard !Task.isCancelled else { break }

                var shouldAutoFinish = false
                await MainActor.run {
                    self.sessionState.stitchedPixelHeight = stepResult.totalH
                    self.sessionState.frameCount = stepResult.frames
                    if let p = stepResult.preview {
                        self.sessionState.previewImage = p
                    }
                    if stepResult.stickyTop > 0 || stepResult.stickyBottom > 0 {
                        self.sessionState.stickyHint = "已防吸顶重影"
                    }

                    switch stepResult.outcome {
                    case .reachedLimit:
                        self.sessionState.statusText = "已达最大高度，自动保存…"
                        shouldAutoFinish = true
                    case .identical:
                        if self.autoScrollDesired && stepResult.streak >= 3 && stepResult.frames >= 1 {
                            self.sessionState.statusText = "已滚到底部，自动完成…"
                            shouldAutoFinish = true
                        }
                    case .stitched:
                        if !self.autoScrollDesired {
                            self.sessionState.statusText = "手动滚动拼接中 · 滚完点完成"
                        }
                    default:
                        break
                    }
                }

                if shouldAutoFinish {
                    try? await Task.sleep(for: .milliseconds(180))
                    await MainActor.run { self.finishAndSave() }
                    break
                }

                let wantAuto = await MainActor.run { self.autoScrollDesired }
                if wantAuto {
                    // If user moved mouse significantly after our initial anchor, hand over cleanly to manual mode!
                    let movedManually = await MainActor.run { () -> Bool in
                        guard self.hasAnchorMouse else { return false }
                        let cur = NSEvent.mouseLocation
                        let dist = hypot(cur.x - self.anchorMouseAppKit.x, cur.y - self.anchorMouseAppKit.y)
                        if dist > 34 {
                            self.autoScrollDesired = false
                            self.sessionState.isAutoScrolling = false
                            self.sessionState.statusText = "已切手动滚动 · 滚完点完成"
                            return true
                        }
                        return false
                    }

                    if !movedManually {
                        let shouldWarp = !sentInitialMove
                        let scrolled = await XPCHelperClient.shared.sendSmoothScrollWheel(
                            screenX: centerQuartzX,
                            screenY: centerQuartzY,
                            deltaLines: -5,
                            moveCursor: shouldWarp
                        )
                        if shouldWarp && scrolled {
                            sentInitialMove = true
                            await MainActor.run {
                                self.anchorMouseAppKit = NSEvent.mouseLocation
                                self.hasAnchorMouse = true
                            }
                        } else if !scrolled {
                            await MainActor.run {
                                self.autoScrollDesired = false
                                self.sessionState.isAutoScrolling = false
                                self.sessionState.statusText = "手动滚轮滚动 · 滚完点完成"
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(220))
                        continue
                    }
                }

                // Manual scroll quiet polling cadence
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func buildScreenCaptureContext(for screen: NSScreen, localFlippedRect: CGRect) async -> (filter: SCContentFilter, config: SCStreamConfiguration)? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        let targetDisplayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let display = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first
        guard let display else { return nil }

        let ownBundleId = Bundle.main.bundleIdentifier
        let excludedApps = content.applications.filter { $0.bundleIdentifier == ownBundleId }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let scale = screen.backingScaleFactor
        let config = SCStreamConfiguration()
        config.sourceRect = localFlippedRect
        config.width = max(32, Int(round(localFlippedRect.width * scale)))
        config.height = max(32, Int(round(localFlippedRect.height * scale)))
        config.showsCursor = false
        config.scalesToFit = true
        return (filter, config)
    }

    // MARK: - Live Overlays & Key Monitors

    private func showLiveOverlays(appKitSelection: CGRect, on screen: NSScreen) {
        let vis = screen.visibleFrame

        // 1. Click-through glowing border frame around selection
        let borderRect = appKitSelection.insetBy(dx: -4, dy: -4)
        let bp = ScrollingNonActivatingPanel(
            contentRect: borderRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        bp.isOpaque = false
        bp.backgroundColor = .clear
        bp.hasShadow = false
        bp.ignoresMouseEvents = true
        bp.level = .statusBar + 2
        bp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        bp.sharingType = .none
        bp.contentView = ScrollingBorderFrameView(frame: NSRect(origin: .zero, size: borderRect.size))
        bp.orderFrontRegardless()
        borderPanel = bp

        // 2. Floating interactive control bar (below selection, or above if near bottom edge)
        let barW: CGFloat = 456
        let barH: CGFloat = 54
        var barX = appKitSelection.midX - barW / 2
        barX = min(max(barX, vis.minX + 8), max(vis.minX + 8, vis.maxX - barW - 8))
        var barY = appKitSelection.minY - barH - 6
        if barY < vis.minY + 6 {
            barY = min(vis.maxY - barH - 6, appKitSelection.maxY + 6)
        }

        let cp = ScrollingNonActivatingPanel(
            contentRect: NSRect(x: barX, y: barY, width: barW, height: barH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cp.isOpaque = false
        cp.backgroundColor = .clear
        cp.hasShadow = false
        cp.ignoresMouseEvents = false
        cp.level = .statusBar + 4
        cp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        cp.sharingType = .none
        cp.contentView = NSHostingView(
            rootView: ScrollingCaptureControlBarView(
                state: sessionState,
                onToggleAuto: { [weak self] in self?.toggleAutoScroll() },
                onFinish: { [weak self] in self?.finishAndSave() },
                onCancel: { [weak self] in self?.cancelSession() }
            )
        )
        cp.orderFrontRegardless()
        controlPanel = cp

        // 3. Mini live preview strip (to the right of selection, or left if tight)
        let prevW: CGFloat = 114
        let prevH: CGFloat = min(350, max(160, appKitSelection.height))
        var prevX = appKitSelection.maxX + 10
        if prevX + prevW > vis.maxX - 6 {
            prevX = max(vis.minX + 6, appKitSelection.minX - prevW - 10)
        }
        let prevY = min(max(appKitSelection.maxY - prevH, vis.minY + 8), max(vis.minY + 8, vis.maxY - prevH - 8))

        let pp = ScrollingNonActivatingPanel(
            contentRect: NSRect(x: prevX, y: prevY, width: prevW, height: prevH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        pp.isOpaque = false
        pp.backgroundColor = .clear
        pp.hasShadow = false
        pp.ignoresMouseEvents = true
        pp.level = .statusBar + 3
        pp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        pp.sharingType = .none
        pp.contentView = NSHostingView(rootView: ScrollingPreviewStripView(state: sessionState))
        pp.orderFrontRegardless()
        previewPanel = pp
    }

    private func installKeyMonitors() {
        removeKeyMonitors()
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                self?.handleControlKey(event.keyCode)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 || event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 {
                Task { @MainActor in
                    self?.handleControlKey(event.keyCode)
                }
                return nil
            }
            return event
        }
    }

    private func handleControlKey(_ keyCode: UInt16) {
        guard isActive else { return }
        switch keyCode {
        case 53: // Esc
            cancelSession()
        case 36, 76: // Return / Enter
            if sessionState.frameCount > 0 {
                finishAndSave()
            }
        case 49: // Space
            toggleAutoScroll()
        default:
            break
        }
    }

    private func removeKeyMonitors() {
        if let m = globalKeyMonitor {
            NSEvent.removeMonitor(m)
            globalKeyMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }

    private func teardownOverlays() {
        removeKeyMonitors()
        pickerPanel?.orderOut(nil)
        pickerPanel?.close()
        pickerPanel = nil
        borderPanel?.orderOut(nil)
        borderPanel?.close()
        borderPanel = nil
        controlPanel?.orderOut(nil)
        controlPanel?.close()
        controlPanel = nil
        previewPanel?.orderOut(nil)
        previewPanel?.close()
        previewPanel = nil
    }
}

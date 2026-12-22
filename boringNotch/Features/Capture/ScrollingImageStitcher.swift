import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Anti-Ghosting Pixel Stitching Engine

enum StitchStepOutcome {
    case initialFrame
    case stitched(addedRows: Int)
    case identical
    case scrolledBackward
    case misaligned
    case reachedLimit
}

struct StitchRowSignature {
    var luma: (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float)
    var edge: (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float)
    var gradEnergy: Float
}

struct StitchMatchResult {
    let dy: Int
    let rgbSAD: Float
    let edgeNCC: Float
    let overlap: Int
    let accepted: Bool
}

final class ScrollingImageStitcher: @unchecked Sendable {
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

    var currentBodyHeight: Int {
        max(1, frameHeight - stickyTop - stickyBottom)
    }

    func appendFrame(_ cgImage: CGImage) -> StitchStepOutcome {
        guard let (rgba, w, h) = Self.extractRGBA8(cgImage), w >= 32, h >= 32 else {
            return .misaligned
        }

        if frameCount == 0 {
            width = w
            frameHeight = h
            xStart = max(0, Int(Double(w) * 0.05))
            xEnd = min(w, Int(Double(w) * 0.93))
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
            yStart: max(0, Int(Double(h) * 0.08)),
            yEnd: min(h, Int(Double(h) * 0.92))
        )
        if wholeDiff < 1.25 {
            unchangedStreak += 1
            return .identical
        }

        // 2. First real scroll transition: test with provisional sticky bars first, then fall back
        //    to zero sticky bars if needed. NEVER lock stickyAnalyzed or trim Frame 0 until a valid
        //    downward scroll actually aligns!
        if !stickyAnalyzed {
            let (candTop, candBottom) = Self.detectStickyBars(
                frame0: lastFullFrameRGBA,
                frame1: rgba,
                width: width,
                frameHeight: frameHeight,
                xStart: xStart,
                xEnd: xEnd
            )

            var chosenTop = candTop
            var chosenBottom = candBottom
            var chosenPrevBody: [UInt8] = []
            var chosenCurrBody: [UInt8] = []
            var chosenCurrSigs: [StitchRowSignature] = []
            var chosenMatch: StitchMatchResult? = nil

            let attempts: [(Int, Int)] = (candTop > 0 || candBottom > 0)
                ? [(candTop, candBottom), (0, 0)]
                : [(0, 0)]

            for (tryTop, tryBottom) in attempts {
                let tryBodyH = frameHeight - tryTop - tryBottom
                guard tryBodyH >= 32 else { continue }
                let prevBody = Self.sliceRows(lastFullFrameRGBA, width: width, startRow: tryTop, rowCount: tryBodyH)
                let prevSigs = Self.computeRowSignatures(prevBody, width: width, height: tryBodyH, xStart: xStart, xEnd: xEnd)
                let currBody = Self.sliceRows(rgba, width: width, startRow: tryTop, rowCount: tryBodyH)
                let currSigs = Self.computeRowSignatures(currBody, width: width, height: tryBodyH, xStart: xStart, xEnd: xEnd)

                if let match = Self.findBestDownwardMatch(
                    prevBody: prevBody,
                    prevSigs: prevSigs,
                    currBody: currBody,
                    currSigs: currSigs,
                    width: width,
                    bodyH: tryBodyH,
                    xStart: xStart,
                    xEnd: xEnd
                ), match.accepted {
                    chosenTop = tryTop
                    chosenBottom = tryBottom
                    chosenPrevBody = prevBody
                    chosenCurrBody = currBody
                    chosenCurrSigs = currSigs
                    chosenMatch = match
                    break
                }
            }

            if let match = chosenMatch {
                unchangedStreak = 0
                stickyTop = chosenTop
                stickyBottom = chosenBottom
                stickyAnalyzed = true

                if stickyBottom > 0 && strips.count == 1 {
                    let keepH = frameHeight - stickyBottom
                    if keepH > 0 {
                        let keepBytes = keepH * width * 4
                        strips[0] = (keepH, Array(strips[0].rgba[0..<keepBytes]))
                        totalBodyHeight = keepH
                    }
                }

                let bodyH = frameHeight - stickyTop - stickyBottom
                let remainingAllowed = Self.maxOutputHeight - stickyBottom - totalBodyHeight
                if remainingAllowed <= 0 {
                    return .reachedLimit
                }
                let rowsToAdd = min(match.dy, remainingAllowed)
                let srcStartRow = bodyH - match.dy
                let newSlice = Self.sliceRows(chosenCurrBody, width: width, startRow: srcStartRow, rowCount: rowsToAdd)
                strips.append((rowsToAdd, newSlice))
                totalBodyHeight += rowsToAdd
                frameCount += 1

                lastFullFrameRGBA = rgba
                lastBodyRGBA = chosenCurrBody
                lastBodySignatures = chosenCurrSigs
                _ = chosenPrevBody

                if totalBodyHeight + stickyBottom >= Self.maxOutputHeight {
                    return .reachedLimit
                }
                return .stitched(addedRows: rowsToAdd)
            }

            // Check if the frame actually scrolled UPWARD (e.g. inverted scroll utility or user scrolled up)
            let fullPrevSigs = Self.computeRowSignatures(lastFullFrameRGBA, width: width, height: frameHeight, xStart: xStart, xEnd: xEnd)
            let fullCurrSigs = Self.computeRowSignatures(rgba, width: width, height: frameHeight, xStart: xStart, xEnd: xEnd)
            if let reverseMatch = Self.findBestDownwardMatch(
                prevBody: rgba,
                prevSigs: fullCurrSigs,
                currBody: lastFullFrameRGBA,
                currSigs: fullPrevSigs,
                width: width,
                bodyH: frameHeight,
                xStart: xStart,
                xEnd: xEnd
            ), reverseMatch.accepted {
                unchangedStreak = 0
                return .scrolledBackward
            }

            // If frame barely changed (e.g. hover tooltip or blinking cursor with no scroll), treat as identical
            if wholeDiff < 5.5 {
                unchangedStreak += 1
                return .identical
            }
            return .misaligned
        }

        // 3. Subsequent frames (stickyTop/stickyBottom already locked after first confirmed scroll)
        let bodyH = frameHeight - stickyTop - stickyBottom
        guard bodyH >= 32 else { return .misaligned }

        let currBodyRGBA = Self.sliceRows(rgba, width: width, startRow: stickyTop, rowCount: bodyH)
        let currSigs = Self.computeRowSignatures(currBodyRGBA, width: width, height: bodyH, xStart: xStart, xEnd: xEnd)

        guard let match = Self.findBestDownwardMatch(
            prevBody: lastBodyRGBA,
            prevSigs: lastBodySignatures,
            currBody: currBodyRGBA,
            currSigs: currSigs,
            width: width,
            bodyH: bodyH,
            xStart: xStart,
            xEnd: xEnd
        ), match.accepted else {
            // Check if scrolled upward
            if let reverseMatch = Self.findBestDownwardMatch(
                prevBody: currBodyRGBA,
                prevSigs: currSigs,
                currBody: lastBodyRGBA,
                currSigs: lastBodySignatures,
                width: width,
                bodyH: bodyH,
                xStart: xStart,
                xEnd: xEnd
            ), reverseMatch.accepted {
                unchangedStreak = 0
                return .scrolledBackward
            }

            // If body itself barely changed (e.g., cursor hover or tiny caret blink), count as unchanged
            let bodyDiff = Self.gridMeanDiff(
                a: lastBodyRGBA,
                b: currBodyRGBA,
                width: width,
                height: bodyH,
                xStart: xStart,
                xEnd: xEnd,
                yStart: 0,
                yEnd: bodyH
            )
            if bodyDiff < 2.2 {
                unchangedStreak += 1
                return .identical
            }
            return .misaligned
        }

        unchangedStreak = 0

        let remainingAllowed = Self.maxOutputHeight - stickyBottom - totalBodyHeight
        if remainingAllowed <= 0 {
            return .reachedLimit
        }
        let rowsToAdd = min(match.dy, remainingAllowed)
        let srcStartRow = bodyH - match.dy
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

    private static func findBestDownwardMatch(
        prevBody: [UInt8],
        prevSigs: [StitchRowSignature],
        currBody: [UInt8],
        currSigs: [StitchRowSignature],
        width: Int,
        bodyH: Int,
        xStart: Int,
        xEnd: Int
    ) -> StitchMatchResult? {
        let minOverlap = max(24, bodyH / 12)
        let minShift = 6
        let maxShift = bodyH - minOverlap
        guard maxShift >= minShift else { return nil }

        // Coarse search via 12-bucket luma+edge row signatures weighted toward textured/text rows
        var candidates: [(dy: Int, score: Float)] = []
        candidates.reserveCapacity(14)

        for dy in minShift...maxShift {
            let ov = bodyH - dy
            let score = coarseOverlapScore(prev: prevSigs, curr: currSigs, dy: dy, overlap: ov)
            if candidates.count < 12 {
                if let nearbyIdx = candidates.firstIndex(where: { abs($0.dy - dy) < 4 }) {
                    if score < candidates[nearbyIdx].score {
                        candidates[nearbyIdx] = (dy, score)
                        candidates.sort { $0.score < $1.score }
                    }
                } else {
                    candidates.append((dy, score))
                    candidates.sort { $0.score < $1.score }
                }
            } else if score < candidates[candidates.count - 1].score {
                if let nearbyIdx = candidates.firstIndex(where: { abs($0.dy - dy) < 4 }) {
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

        // Fine 2D RGB SAD + High-Pass Edge NCC verification around top coarse candidates
        var bestDy = -1
        var bestSAD: Float = .greatestFiniteMagnitude
        var bestNCC: Float = -1
        var bestRank: Float = .greatestFiniteMagnitude
        var tested = Set<Int>()

        for cand in candidates.prefix(8) {
            let lo = max(minShift, cand.dy - 2)
            let hi = min(maxShift, cand.dy + 2)
            for dy in lo...hi where !tested.contains(dy) {
                tested.insert(dy)
                let ov = bodyH - dy
                let (sad, ncc) = fine2DMetrics(
                    prev: prevBody,
                    curr: currBody,
                    width: width,
                    dy: dy,
                    overlap: ov,
                    xStart: xStart,
                    xEnd: xEnd
                )
                let rank = sad - 18.0 * max(0, ncc)
                if rank < bestRank {
                    bestRank = rank
                    bestSAD = sad
                    bestNCC = ncc
                    bestDy = dy
                }
            }
        }

        guard bestDy >= minShift else { return nil }

        // Guard against non-scroll local changes (hover tooltips, blinking carets, video thumbnails):
        // if zero shift (dy == 0) matches clearly better than the best shifted candidate, no scroll happened!
        let (zeroSAD, zeroNCC) = fine2DMetrics(
            prev: prevBody,
            curr: currBody,
            width: width,
            dy: 0,
            overlap: bodyH,
            xStart: xStart,
            xEnd: xEnd
        )
        let zeroRank = zeroSAD - 18.0 * max(0, zeroNCC)
        if zeroSAD < 10.0 && zeroRank <= bestRank + 2.5 {
            return StitchMatchResult(dy: bestDy, rgbSAD: bestSAD, edgeNCC: bestNCC, overlap: bodyH - bestDy, accepted: false)
        }

        let overlapH = bodyH - bestDy
        let sadThreshold: Float = (overlapH >= bodyH / 3) ? 21.0 : 15.5
        // Accept strong RGB match OR strong high-pass edge correlation (handles fixed wallpapers, translucent panes & tooltips)
        let accepted = (bestSAD <= sadThreshold)
            || (bestNCC >= 0.58 && bestSAD <= 48.0 && overlapH >= max(48, bodyH / 6))
        return StitchMatchResult(dy: bestDy, rgbSAD: bestSAD, edgeNCC: bestNCC, overlap: overlapH, accepted: accepted)
    }

    private static func detectStickyBars(
        frame0: [UInt8],
        frame1: [UInt8],
        width: Int,
        frameHeight: Int,
        xStart: Int,
        xEnd: Int
    ) -> (top: Int, bottom: Int) {
        let maxTop = min(220, Int(Double(frameHeight) * 0.25))
        let maxBottom = min(180, Int(Double(frameHeight) * 0.20))

        var top = 0
        while top < maxTop {
            let diff = rowMeanDiff(a: frame0, b: frame1, width: width, row: top, xStart: xStart, xEnd: xEnd)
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
            let diff = rowMeanDiff(a: frame0, b: frame1, width: width, row: row, xStart: xStart, xEnd: xEnd)
            if diff < 2.6 {
                bottom += 1
            } else {
                break
            }
        }
        if bottom < 8 { bottom = 0 }

        let remaining = frameHeight - top - bottom
        if remaining < max(48, frameHeight / 2) {
            return (0, 0)
        }
        return (top, bottom)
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
        let span = max(12, xEnd - xStart)
        let samplesPerBucket = 4
        let totalSamples = 12 * samplesPerBucket

        for r in 0..<height {
            let rowOff = r * width * 4
            var lVals = [Float](repeating: 0, count: 12)
            var eVals = [Float](repeating: 0, count: 12)
            var gradSum: Float = 0
            var prevLuma: Float = -1

            for b in 0..<12 {
                var lAcc: Float = 0
                var eAcc: Float = 0
                for s in 0..<samplesPerBucket {
                    let sampleIdx = b * samplesPerBucket + s
                    let x = xStart + (sampleIdx * span) / totalSamples
                    let idx = rowOff + x * 4
                    let luma = 0.299 * Float(rgba[idx]) + 0.587 * Float(rgba[idx + 1]) + 0.114 * Float(rgba[idx + 2])
                    lAcc += luma
                    if prevLuma >= 0 {
                        let g = abs(luma - prevLuma)
                        eAcc += g
                        gradSum += g
                    }
                    prevLuma = luma
                }
                lVals[b] = lAcc / Float(samplesPerBucket)
                eVals[b] = eAcc / Float(samplesPerBucket)
            }

            sigs.append(StitchRowSignature(
                luma: (lVals[0], lVals[1], lVals[2], lVals[3], lVals[4], lVals[5],
                       lVals[6], lVals[7], lVals[8], lVals[9], lVals[10], lVals[11]),
                edge: (eVals[0], eVals[1], eVals[2], eVals[3], eVals[4], eVals[5],
                       eVals[6], eVals[7], eVals[8], eVals[9], eVals[10], eVals[11]),
                gradEnergy: gradSum / Float(max(1, totalSamples - 1))
            ))
        }
        return sigs
    }

    private static func coarseOverlapScore(prev: [StitchRowSignature], curr: [StitchRowSignature], dy: Int, overlap: Int) -> Float {
        let probes = min(48, overlap)
        var weightedErr: Float = 0
        var weightSum: Float = 0
        for p in 0..<probes {
            let k = (p * overlap) / probes
            let a = prev[dy + k]
            let b = curr[k]
            let ld = abs(a.luma.0 - b.luma.0) + abs(a.luma.1 - b.luma.1) + abs(a.luma.2 - b.luma.2)
                + abs(a.luma.3 - b.luma.3) + abs(a.luma.4 - b.luma.4) + abs(a.luma.5 - b.luma.5)
                + abs(a.luma.6 - b.luma.6) + abs(a.luma.7 - b.luma.7) + abs(a.luma.8 - b.luma.8)
                + abs(a.luma.9 - b.luma.9) + abs(a.luma.10 - b.luma.10) + abs(a.luma.11 - b.luma.11)
            let ed = abs(a.edge.0 - b.edge.0) + abs(a.edge.1 - b.edge.1) + abs(a.edge.2 - b.edge.2)
                + abs(a.edge.3 - b.edge.3) + abs(a.edge.4 - b.edge.4) + abs(a.edge.5 - b.edge.5)
                + abs(a.edge.6 - b.edge.6) + abs(a.edge.7 - b.edge.7) + abs(a.edge.8 - b.edge.8)
                + abs(a.edge.9 - b.edge.9) + abs(a.edge.10 - b.edge.10) + abs(a.edge.11 - b.edge.11)
            let w: Float = 1.0 + min(4.0, 0.30 * (a.gradEnergy + b.gradEnergy) * 0.5)
            weightedErr += ((ld / 12.0) + 1.35 * (ed / 12.0)) * w
            weightSum += w
        }
        return weightedErr / max(1.0, weightSum)
    }

    private static func fine2DMetrics(prev: [UInt8], curr: [UInt8], width: Int, dy: Int, overlap: Int, xStart: Int, xEnd: Int) -> (sad: Float, ncc: Float) {
        let rows = min(40, overlap)
        let cols = 56
        let xSpan = max(1, xEnd - xStart)
        var sadSum: Int = 0
        var dot: Double = 0
        var pNormSq: Double = 0
        var cNormSq: Double = 0

        for r in 0..<rows {
            let k = (r * overlap) / rows
            let prevRowOff = (dy + k) * width * 4
            let currRowOff = k * width * 4
            var prevPLuma: Double = 0
            var prevCLuma: Double = 0
            for c in 0..<cols {
                let x = xStart + (c * xSpan) / cols
                let pIdx = prevRowOff + x * 4
                let cIdx = currRowOff + x * 4
                let pr = Int(prev[pIdx])
                let pg = Int(prev[pIdx + 1])
                let pb = Int(prev[pIdx + 2])
                let cr = Int(curr[cIdx])
                let cg = Int(curr[cIdx + 1])
                let cb = Int(curr[cIdx + 2])
                sadSum += abs(pr - cr) + abs(pg - cg) + abs(pb - cb)

                let pLuma = 0.299 * Double(pr) + 0.587 * Double(pg) + 0.114 * Double(pb)
                let cLuma = 0.299 * Double(cr) + 0.587 * Double(cg) + 0.114 * Double(cb)
                if c > 0 {
                    let pHp = pLuma - prevPLuma
                    let cHp = cLuma - prevCLuma
                    dot += pHp * cHp
                    pNormSq += pHp * pHp
                    cNormSq += cHp * cHp
                }
                prevPLuma = pLuma
                prevCLuma = cLuma
            }
        }
        let sad = Float(sadSum) / Float(max(1, rows * cols * 3))
        let denom = sqrt(pNormSq * cNormSq)
        let ncc: Float = (pNormSq > 6400.0 && cNormSq > 6400.0 && denom > 1e-6) ? Float(dot / denom) : 0.0
        return (sad, ncc)
    }
}

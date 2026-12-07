//
//  VideoDemoComposition.swift
//  boringNotch
//
//  Shared CoreImage + AVMutableVideoComposition Metal GPU rendering pipeline for both
//  real-time AVPlayer preview and rendered video export:
//  - Free normalized crop
//  - Smoothstep-eased zoom focus keyframes (sub-pixel GPU zoom, zero jitter)
//  - Curated gradient backdrop + rounded corners + soft drop shadow
//

import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI

// MARK: - Edit Models

enum DemoBackgroundPreset: String, CaseIterable, Identifiable {
    case midnightAurora
    case deepOcean
    case sunsetAmber
    case emeraldGlow
    case mistyViolet
    case obsidianMinimal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .midnightAurora: return "极光暗夜"
        case .deepOcean: return "深海霓虹"
        case .sunsetAmber: return "暖日琥珀"
        case .emeraldGlow: return "青翠极光"
        case .mistyViolet: return "雾紫星云"
        case .obsidianMinimal: return "纯黑极简"
        }
    }

    var startRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .midnightAurora: return (0.09, 0.12, 0.28)
        case .deepOcean: return (0.04, 0.22, 0.38)
        case .sunsetAmber: return (0.36, 0.14, 0.24)
        case .emeraldGlow: return (0.06, 0.26, 0.22)
        case .mistyViolet: return (0.20, 0.12, 0.34)
        case .obsidianMinimal: return (0.08, 0.08, 0.10)
        }
    }

    var endRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .midnightAurora: return (0.28, 0.14, 0.42)
        case .deepOcean: return (0.10, 0.48, 0.62)
        case .sunsetAmber: return (0.76, 0.38, 0.20)
        case .emeraldGlow: return (0.14, 0.56, 0.44)
        case .mistyViolet: return (0.44, 0.26, 0.56)
        case .obsidianMinimal: return (0.16, 0.17, 0.20)
        }
    }

    var previewGradient: LinearGradient {
        let s = startRGB
        let e = endRGB
        return LinearGradient(
            colors: [
                Color(red: s.0, green: s.1, blue: s.2),
                Color(red: e.0, green: e.1, blue: e.2)
            ],
            startPoint: .bottomLeading,
            endPoint: .topTrailing
        )
    }

    var ciStartColor: CIColor {
        let s = startRGB
        return CIColor(red: s.0, green: s.1, blue: s.2, alpha: 1.0)
    }

    var ciEndColor: CIColor {
        let e = endRGB
        return CIColor(red: e.0, green: e.1, blue: e.2, alpha: 1.0)
    }
}

struct DemoZoomSegment: Identifiable, Equatable {
    let id: UUID
    var startTime: Double
    var duration: Double
    var scale: CGFloat      // 1.3 ... 2.5
    var focusX: CGFloat     // 0 ... 1 (left -> right)
    var focusY: CGFloat     // 0 ... 1 (top -> bottom)

    var endTime: Double { startTime + duration }

    init(
        id: UUID = UUID(),
        startTime: Double,
        duration: Double = 2.4,
        scale: CGFloat = 1.75,
        focusX: CGFloat = 0.5,
        focusY: CGFloat = 0.5
    ) {
        self.id = id
        self.startTime = startTime
        self.duration = duration
        self.scale = scale
        self.focusX = focusX
        self.focusY = focusY
    }
}

enum VideoExportPreset: String, CaseIterable, Identifiable {
    case losslessTrim
    case mp4Share
    case mp4Compressed
    case gifHighQuality

    var id: String { rawValue }

    var label: String {
        switch self {
        case .losslessTrim: return "无损秒裁"
        case .mp4Share: return "MP4 高清"
        case .mp4Compressed: return "MP4 压缩"
        case .gifHighQuality: return "高清 GIF"
        }
    }

    var fileSuffix: String {
        switch self {
        case .losslessTrim: return "_精剪"
        case .mp4Share: return "_精剪"
        case .mp4Compressed: return "_压缩"
        case .gifHighQuality: return ""
        }
    }
}

enum VideoResolutionPreset: Int, CaseIterable, Identifiable {
    case original = 0
    case p1080 = 1080
    case p720 = 720

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .original: return "原画"
        case .p1080: return "1080p"
        case .p720: return "720p"
        }
    }
}

enum VideoFPSPreset: Int, CaseIterable, Identifiable {
    case original = 0
    case fps60 = 60
    case fps30 = 30
    case fps20 = 20
    case fps15 = 15

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .original: return "原帧率"
        case .fps60: return "60fps"
        case .fps30: return "30fps"
        case .fps20: return "20fps"
        case .fps15: return "15fps"
        }
    }
}

struct VideoDemoEditState: Equatable {
    var trimStart: Double = 0
    var trimEnd: Double = 0
    /// Normalized top-left crop rect (0...1).
    var cropRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    var enableBackground: Bool = false
    var backgroundPreset: DemoBackgroundPreset = .midnightAurora
    var backgroundPadding: CGFloat = 0.075
    var cornerRadius: CGFloat = 18

    var zoomSegments: [DemoZoomSegment] = []

    var muteAudio: Bool = false
    var exportPreset: VideoExportPreset = .mp4Share
    var resolutionPreset: VideoResolutionPreset = .original
    var fpsPreset: VideoFPSPreset = .original

    var hasCrop: Bool {
        cropRect.origin.x > 0.002
            || cropRect.origin.y > 0.002
            || cropRect.size.width < 0.998
            || cropRect.size.height < 0.998
    }

    var hasDemoStyling: Bool {
        enableBackground || !zoomSegments.isEmpty
    }

    var requiresPreviewComposition: Bool {
        hasCrop || hasDemoStyling
    }
}

// MARK: - CoreImage GPU Composition Builder

enum VideoDemoCompositionBuilder {
    static func build(
        for asset: AVAsset,
        state: VideoDemoEditState,
        compositionTimeOffset: Double,
        targetMaxHeight: Int = 0,
        renderFPS: Int = 0
    ) -> AVMutableVideoComposition? {
        guard let vTrack = asset.tracks(withMediaType: .video).first else { return nil }
        let rawSize = vTrack.naturalSize.applying(vTrack.preferredTransform)
        let srcW = max(2, abs(rawSize.width))
        let srcH = max(2, abs(rawSize.height))

        let croppedW = state.hasCrop ? max(16, srcW * state.cropRect.width) : srcW
        let croppedH = state.hasCrop ? max(16, srcH * state.cropRect.height) : srcH

        // When gradient backdrop is enabled, preserve cropped aspect ratio cleanly inside output canvas
        var outW = croppedW
        var outH = croppedH
        if targetMaxHeight > 0 && outH > CGFloat(targetMaxHeight) {
            let ratio = CGFloat(targetMaxHeight) / outH
            outW *= ratio
            outH = CGFloat(targetMaxHeight)
        }
        let evenW = CGFloat(max(32, (Int(outW.rounded()) / 2) * 2))
        let evenH = CGFloat(max(32, (Int(outH.rounded()) / 2) * 2))
        let renderSize = CGSize(width: evenW, height: evenH)

        let capturedState = state
        let timeOffset = compositionTimeOffset

        let composition = AVMutableVideoComposition(asset: asset) { request in
            let originalTime = request.compositionTime.seconds + timeOffset
            let rendered = Self.renderFrame(
                sourceImage: request.sourceImage,
                state: capturedState,
                originalTime: originalTime,
                renderSize: renderSize
            )
            request.finish(with: rendered, context: nil)
        }

        composition.renderSize = renderSize
        let nominal = Double(vTrack.nominalFrameRate)
        let fps: Int = {
            if renderFPS > 0 { return min(144, max(10, renderFPS)) }
            if nominal >= 10 && nominal <= 150 { return Int(nominal.rounded()) }
            return 60
        }()
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        return composition
    }

    static func activeZoomTransform(at time: Double, segments: [DemoZoomSegment]) -> (scale: CGFloat, focusX: CGFloat, focusY: CGFloat) {
        var bestScale: CGFloat = 1.0
        var bestX: CGFloat = 0.5
        var bestY: CGFloat = 0.5

        for seg in segments {
            guard time >= seg.startTime && time <= seg.endTime && seg.duration > 0.05 else { continue }
            let ease = min(0.45, seg.duration * 0.30)
            let weight: Double
            if ease > 0.01 && time < seg.startTime + ease {
                let u = max(0, min(1, (time - seg.startTime) / ease))
                weight = u * u * (3 - 2 * u)
            } else if ease > 0.01 && time > seg.endTime - ease {
                let u = max(0, min(1, (seg.endTime - time) / ease))
                weight = u * u * (3 - 2 * u)
            } else {
                weight = 1.0
            }
            let s = 1.0 + (seg.scale - 1.0) * CGFloat(weight)
            if s > bestScale {
                bestScale = s
                bestX = seg.focusX
                bestY = seg.focusY
            }
        }
        return (bestScale, bestX, bestY)
    }

    private static func renderFrame(
        sourceImage: CIImage,
        state: VideoDemoEditState,
        originalTime: Double,
        renderSize: CGSize
    ) -> CIImage {
        let outputRect = CGRect(origin: .zero, size: renderSize)

        // Normalize source image to (0, 0)
        var frame = sourceImage.transformed(
            by: CGAffineTransform(translationX: -sourceImage.extent.origin.x, y: -sourceImage.extent.origin.y)
        )
        var frameW = max(1, frame.extent.width)
        var frameH = max(1, frame.extent.height)

        // 1. Apply normalized top-left crop
        if state.hasCrop {
            let cx = max(0, min(0.95, state.cropRect.origin.x))
            let cy = max(0, min(0.95, state.cropRect.origin.y))
            let cw = max(0.05, min(1.0 - cx, state.cropRect.size.width))
            let ch = max(0.05, min(1.0 - cy, state.cropRect.size.height))

            let pxX = cx * frameW
            let pxW = cw * frameW
            let pxH = ch * frameH
            let pxY = (1.0 - cy - ch) * frameH

            let cropRectCI = CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
            frame = frame
                .cropped(to: cropRectCI)
                .transformed(by: CGAffineTransform(translationX: -pxX, y: -pxY))
            frameW = max(1, pxW)
            frameH = max(1, pxH)
        }

        // 2. Apply smooth sub-pixel GPU zoom clamped strictly inside frame bounds
        if !state.zoomSegments.isEmpty {
            let zoom = activeZoomTransform(at: originalTime, segments: state.zoomSegments)
            if zoom.scale > 1.001 {
                let s = zoom.scale
                let visW = frameW / s
                let visH = frameH / s
                let fx = zoom.focusX * frameW
                let fy = (1.0 - zoom.focusY) * frameH
                let ox = max(0, min(frameW - visW, fx - visW / 2))
                let oy = max(0, min(frameH - visH, fy - visH / 2))
                let zoomRect = CGRect(x: ox, y: oy, width: visW, height: visH)

                frame = frame
                    .cropped(to: zoomRect)
                    .transformed(by: CGAffineTransform(translationX: -ox, y: -oy))
                    .transformed(by: CGAffineTransform(scaleX: s, y: s))
                    .cropped(to: CGRect(x: 0, y: 0, width: frameW, height: frameH))
            }
        }

        // 3. Direct output when backdrop is off
        guard state.enableBackground else {
            let sx = renderSize.width / frameW
            let sy = renderSize.height / frameH
            return frame
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: outputRect)
        }

        // 4. Demo styling: Gradient backdrop + soft shadow + rounded video frame
        let gradientFilter = CIFilter.linearGradient()
        gradientFilter.point0 = CGPoint(x: 0, y: 0)
        gradientFilter.point1 = CGPoint(x: renderSize.width, y: renderSize.height)
        gradientFilter.color0 = state.backgroundPreset.ciStartColor
        gradientFilter.color1 = state.backgroundPreset.ciEndColor
        let backdrop = (gradientFilter.outputImage ?? CIImage(color: .black)).cropped(to: outputRect)

        let padFraction = max(0.03, min(0.16, state.backgroundPadding))
        let availW = renderSize.width * (1.0 - padFraction * 2.0)
        let availH = renderSize.height * (1.0 - padFraction * 2.0)
        let fitScale = min(availW / frameW, availH / frameH)
        let innerW = frameW * fitScale
        let innerH = frameH * fitScale
        let innerX = (renderSize.width - innerW) / 2.0
        let innerY = (renderSize.height - innerH) / 2.0
        let innerRect = CGRect(x: innerX, y: innerY, width: innerW, height: innerH)

        let positionedVideo = frame
            .transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
            .transformed(by: CGAffineTransform(translationX: innerX, y: innerY))

        let scaledRadius = Float(max(0, state.cornerRadius * (renderSize.height / 1080.0)))

        // Rounded corner alpha mask
        let maskGen = CIFilter.roundedRectangleGenerator()
        maskGen.extent = innerRect
        maskGen.radius = scaledRadius
        maskGen.color = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        let roundedMask = (maskGen.outputImage ?? CIImage(color: .white).cropped(to: innerRect))

        // Soft drop shadow underneath rounded frame
        let shadowGen = CIFilter.roundedRectangleGenerator()
        shadowGen.extent = innerRect
        shadowGen.radius = scaledRadius
        shadowGen.color = CIColor(red: 0, green: 0, blue: 0, alpha: 0.46)
        let shadowBlurRadius = Float(max(8, renderSize.height * 0.022))
        let shadowOffsetY = -max(4, renderSize.height * 0.012)
        var backgroundWithShadow = backdrop
        if let rawShadow = shadowGen.outputImage {
            let blur = CIFilter.gaussianBlur()
            blur.inputImage = rawShadow.transformed(by: CGAffineTransform(translationX: 0, y: shadowOffsetY))
            blur.radius = shadowBlurRadius
            if let blurredShadow = blur.outputImage {
                backgroundWithShadow = blurredShadow.composited(over: backdrop).cropped(to: outputRect)
            }
        }

        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = positionedVideo
        blend.backgroundImage = backgroundWithShadow
        blend.maskImage = roundedMask

        return (blend.outputImage ?? positionedVideo).cropped(to: outputRect)
    }
}

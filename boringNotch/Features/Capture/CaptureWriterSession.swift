import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Defaults
import Foundation
import IOKit.pwr_mgt
import QuartzCore
import ScreenCaptureKit
import SwiftUI

// MARK: - Capture Writer Session (Dedicated Serial Queue, Zero Main-Thread Contention)

final class CaptureWriterSession: NSObject, SCStreamOutput, SCStreamDelegate {
    private let outputURL: URL
    private let pixelWidth: Int
    private let pixelHeight: Int
    private let fps: Int
    private let captureSystemAudio: Bool
    private let captureMicrophone: Bool
    private let sourceRect: CGRect?
    private let onUnexpectedStop: (String) -> Void

    private let captureQueue = DispatchQueue(label: "boringNotch.screenCapture.writer", qos: .userInitiated)
    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?

    private var isWriting: Bool = false
    private var sessionStarted: Bool = false
    private var firstAdjustedPTS: CMTime = .invalid
    private var isPaused: Bool = false
    private var pauseStartPTS: CMTime?
    private var totalPausedOffset: CMTime = .zero
    private var lastVideoPTS: CMTime = .invalid
    private var hasStopped: Bool = false

    init(
        outputURL: URL,
        pixelWidth: Int,
        pixelHeight: Int,
        fps: Int,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        sourceRect: CGRect?,
        onUnexpectedStop: @escaping (String) -> Void
    ) {
        self.outputURL = outputURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.fps = fps
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.sourceRect = sourceRect
        self.onUnexpectedStop = onUnexpectedStop
        super.init()
    }

    func start(with filter: SCContentFilter) async throws {
        try setupWriter()

        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = fps > 60 ? 6 : 4
        if let rect = sourceRect {
            config.sourceRect = rect
        }

        if captureSystemAudio {
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
        }

        if captureMicrophone {
            if #available(macOS 15.0, *) {
                config.captureMicrophone = true
            }
        }

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        if captureSystemAudio {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
        }
        if captureMicrophone {
            if #available(macOS 15.0, *) {
                try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: captureQueue)
            }
        }

        stream = scStream
        try await scStream.startCapture()
        captureQueue.sync {
            self.isWriting = true
        }
    }

    func setPaused(_ paused: Bool) {
        captureQueue.async { [weak self] in
            guard let self, self.isWriting else { return }
            self.isPaused = paused
        }
    }

    func stopAndFinalize() async -> URL? {
        let shouldStop = captureQueue.sync { () -> Bool in
            if hasStopped { return false }
            hasStopped = true
            isWriting = false
            return true
        }
        guard shouldStop else { return nil }

        if let scStream = stream {
            try? await scStream.stopCapture()
            stream = nil
        }

        return await withCheckedContinuation { continuation in
            captureQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let writer = self.assetWriter else {
                    continuation.resume(returning: nil)
                    return
                }

                guard self.sessionStarted, writer.status == .writing else {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: self.outputURL)
                    self.releaseWriter()
                    continuation.resume(returning: nil)
                    return
                }

                self.videoInput?.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micAudioInput?.markAsFinished()

                writer.finishWriting { [weak self] in
                    guard let self else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let ok = writer.status == .completed && FileManager.default.fileExists(atPath: self.outputURL.path)
                    let resultURL = ok ? self.outputURL : nil
                    if !ok {
                        try? FileManager.default.removeItem(at: self.outputURL)
                    }
                    self.releaseWriter()
                    continuation.resume(returning: resultURL)
                }
            }
        }
    }

    func stopSyncForTermination() {
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            _ = await self.stopAndFinalize()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
    }

    // MARK: - Writer Setup

    private func setupWriter() throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        // Use HEVC VideoToolbox above 60fps (required for smooth 2K@144fps on Apple M4)
        let useHEVC = fps > 60
        let pixelsPerSec = Double(pixelWidth * pixelHeight) * Double(fps)
        let targetBitrate: Int = useHEVC
            ? min(40_000_000, max(12_000_000, Int(pixelsPerSec * 0.085)))
            : min(24_000_000, max(6_000_000, Int(pixelsPerSec * 0.10)))

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: targetBitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false
        ]
        if !useHEVC {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: pixelWidth,
            AVVideoHeightKey: pixelHeight,
            AVVideoCompressionPropertiesKey: compressionProps
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw NSError(domain: "ScreenRecorder", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法初始化视频编码器"])
        }
        writer.add(vInput)

        var stereoLayout = AudioChannelLayout()
        stereoLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &stereoLayout, count: MemoryLayout<AudioChannelLayout>.size)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
            AVChannelLayoutKey: layoutData
        ]

        if captureSystemAudio {
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) {
                writer.add(aInput)
                systemAudioInput = aInput
            }
        }

        if captureMicrophone {
            if #available(macOS 15.0, *) {
                let mInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                mInput.expectsMediaDataInRealTime = true
                if writer.canAdd(mInput) {
                    writer.add(mInput)
                    micAudioInput = mInput
                }
            }
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "ScreenRecorder", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法开始写入录屏文件"])
        }

        assetWriter = writer
        videoInput = vInput
    }

    private func releaseWriter() {
        assetWriter = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isWriting,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let writer = assetWriter,
              writer.status == .writing else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid && rawPTS.isNumeric else { return }

        switch type {
        case .screen:
            // Filter out idle/blank/suspended frames
            if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachmentsArray.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

            if isPaused {
                if pauseStartPTS == nil {
                    pauseStartPTS = rawPTS
                }
                return
            }

            if let pStart = pauseStartPTS {
                let delta = CMTimeSubtract(rawPTS, pStart)
                if delta.isValid && delta.seconds > 0 {
                    totalPausedOffset = CMTimeAdd(totalPausedOffset, delta)
                }
                pauseStartPTS = nil
            }

            guard let adjustedBuffer = retimeSampleBuffer(sampleBuffer, offset: totalPausedOffset) else { return }
            let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjustedBuffer)

            if lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, lastVideoPTS) <= 0 {
                return
            }

            if !sessionStarted {
                writer.startSession(atSourceTime: adjustedPTS)
                firstAdjustedPTS = adjustedPTS
                sessionStarted = true
            }

            if let vInput = videoInput, vInput.isReadyForMoreMediaData {
                if vInput.append(adjustedBuffer) {
                    lastVideoPTS = adjustedPTS
                }
            }

        case .audio:
            guard sessionStarted, !isPaused, pauseStartPTS == nil,
                  let aInput = systemAudioInput, aInput.isReadyForMoreMediaData else { return }
            guard let adjustedBuffer = retimeSampleBuffer(sampleBuffer, offset: totalPausedOffset) else { return }
            let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjustedBuffer)
            if firstAdjustedPTS.isValid && CMTimeCompare(adjustedPTS, firstAdjustedPTS) < 0 { return }
            _ = aInput.append(adjustedBuffer)

        default:
            if #available(macOS 15.0, *), type == .microphone {
                guard sessionStarted, !isPaused, pauseStartPTS == nil,
                      let mInput = micAudioInput, mInput.isReadyForMoreMediaData else { return }
                guard let adjustedBuffer = retimeSampleBuffer(sampleBuffer, offset: totalPausedOffset) else { return }
                let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjustedBuffer)
                if firstAdjustedPTS.isValid && CMTimeCompare(adjustedPTS, firstAdjustedPTS) < 0 { return }
                _ = mInput.append(adjustedBuffer)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let wasActive = captureQueue.sync { isWriting && !hasStopped }
        if wasActive {
            onUnexpectedStop("录屏意外中断：\(error.localizedDescription)")
        }
    }

    private func retimeSampleBuffer(_ buffer: CMSampleBuffer, offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return buffer }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else { return nil }
        var timingInfo = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timingInfo, entriesNeededOut: &count) == noErr else {
            return nil
        }
        for i in 0..<count {
            if timingInfo[i].presentationTimeStamp.isValid {
                timingInfo[i].presentationTimeStamp = CMTimeSubtract(timingInfo[i].presentationTimeStamp, offset)
            }
            if timingInfo[i].decodeTimeStamp.isValid {
                timingInfo[i].decodeTimeStamp = CMTimeSubtract(timingInfo[i].decodeTimeStamp, offset)
            }
        }
        var outBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: buffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &outBuffer
        )
        return status == noErr ? outBuffer : nil
    }
}

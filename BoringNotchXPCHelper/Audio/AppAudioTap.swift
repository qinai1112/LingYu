import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - Single Per-App Real-Time Audio Tap (Lock-Free Audio Thread)

final class AppAudioTap {
    let appKey: String
    let processObjectIDs: [AudioObjectID]
    let outputDeviceUID: String

    private let tapID: AudioObjectID
    private let aggregateDeviceID: AudioObjectID
    private var ioProcID: AudioDeviceIOProcID?
    private let gainStorage: UnsafeMutablePointer<Float>
    private let smoothedStorage: UnsafeMutablePointer<Float>
    private var isDestroyed: Bool = false

    init(
        appKey: String,
        processObjectIDs: [AudioObjectID],
        outputDeviceUID: String,
        tapID: AudioObjectID,
        aggregateDeviceID: AudioObjectID,
        initialGain: Float
    ) {
        self.appKey = appKey
        self.processObjectIDs = processObjectIDs
        self.outputDeviceUID = outputDeviceUID
        self.tapID = tapID
        self.aggregateDeviceID = aggregateDeviceID

        self.gainStorage = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        self.gainStorage.initialize(to: max(0.0, min(1.0, initialGain)))

        self.smoothedStorage = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        self.smoothedStorage.initialize(to: max(0.0, min(1.0, initialGain)))
    }

    deinit {
        stopAndDestroy()
        gainStorage.deinitialize(count: 1)
        gainStorage.deallocate()
        smoothedStorage.deinitialize(count: 1)
        smoothedStorage.deallocate()
    }

    func setTargetGain(_ gain: Float) {
        gainStorage.pointee = max(0.0, min(1.0, gain))
    }

    func start() -> Bool {
        let targetPtr = gainStorage
        let smoothPtr = smoothedStorage

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateDeviceID, nil) { _, inInputData, _, outOutputData, _ in
            let targetGain = targetPtr.pointee
            var currentGain = smoothPtr.pointee

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)

            guard !inList.isEmpty, !outList.isEmpty else { return }

            let bufferPairs = min(inList.count, outList.count)
            for b in 0..<bufferPairs {
                let inBuf = inList[b]
                let outBuf = outList[b]
                guard let inRaw = inBuf.mData, let outRaw = outBuf.mData else { continue }

                let inFloats = inRaw.assumingMemoryBound(to: Float.self)
                let outFloats = outRaw.assumingMemoryBound(to: Float.self)
                let inSampleCount = Int(inBuf.mDataByteSize) / MemoryLayout<Float>.size
                let outSampleCount = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
                let samples = min(inSampleCount, outSampleCount)

                // Smooth zipper-free gain ramp per sample
                var g = currentGain
                for i in 0..<samples {
                    g += (targetGain - g) * 0.008
                    outFloats[i] = inFloats[i] * g
                }
                if outSampleCount > samples {
                    for i in samples..<outSampleCount {
                        outFloats[i] = 0
                    }
                }
                if b == 0 {
                    currentGain = g
                }
            }

            // Silence any remaining output buffers
            if outList.count > bufferPairs {
                for b in bufferPairs..<outList.count {
                    if let outRaw = outList[b].mData {
                        memset(outRaw, 0, Int(outList[b].mDataByteSize))
                    }
                }
            }

            smoothPtr.pointee = currentGain
        }

        guard createStatus == noErr, let validProcID = procID else {
            return false
        }
        ioProcID = validProcID

        let startStatus = AudioDeviceStart(aggregateDeviceID, validProcID)
        return startStatus == noErr
    }

    func stopAndDestroy() {
        guard !isDestroyed else { return }
        isDestroyed = true

        if let procID = ioProcID {
            _ = AudioDeviceStop(aggregateDeviceID, procID)
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
        }
    }
}

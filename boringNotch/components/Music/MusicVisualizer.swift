//
//  MusicVisualizer.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//  LingYu 5.2.0: Timer-free pre-generated CAKeyframeAnimation spectrum with
//  occlusion, screen-sleep/lock, Reduce Motion, and Low Power Mode awareness.
//

import AppKit
import Cocoa
import Combine
import QuartzCore
import SwiftUI

final class AudioSpectrum: NSView {
    private var barLayers: [CAShapeLayer] = []
    private var isPlaying: Bool = false
    private var isAnimatingLayers: Bool = false
    private var windowOcclusionObserver: NSObjectProtocol?
    private var policyCancellables = Set<AnyCancellable>()
    private let diagnosticsId = "music.spectrum.\(UUID().uuidString.prefix(8))"

    /// Staggered non-resonant periods & keyframe tables so the 4 bars never jump in unison
    /// while maintaining the original [0.35, 1.0] height range and lively visual cadence.
    private static let barDurations: [CFTimeInterval] = [2.8, 3.5, 4.1, 3.2]
    private static let barKeyframeValues: [[CGFloat]] = [
        [0.35, 0.92, 0.46, 0.78, 0.40, 1.00, 0.54, 0.84, 0.38, 0.68, 0.35],
        [0.35, 0.62, 0.98, 0.42, 0.86, 0.50, 0.74, 0.96, 0.44, 0.80, 0.35],
        [0.35, 0.84, 0.44, 1.00, 0.56, 0.72, 0.38, 0.90, 0.52, 0.76, 0.35],
        [0.35, 0.54, 0.88, 0.38, 0.76, 0.95, 0.48, 0.66, 0.92, 0.42, 0.35]
    ]
    private static let staticReduceMotionScales: [CGFloat] = [0.50, 0.82, 0.64, 0.90]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupBars()
        observeSystemPolicy()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupBars()
        observeSystemPolicy()
    }

    deinit {
        if let obs = windowOcclusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
    }

    private func setupBars() {
        let barWidth: CGFloat = 2
        let barCount = 4
        let spacing: CGFloat = barWidth
        let totalWidth = CGFloat(barCount) * (barWidth + spacing)
        let totalHeight: CGFloat = 14
        frame.size = CGSize(width: totalWidth, height: totalHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< barCount {
            let xPosition = CGFloat(i) * (barWidth + spacing)
            let barLayer = CAShapeLayer()
            barLayer.frame = CGRect(x: xPosition, y: 0, width: barWidth, height: totalHeight)
            barLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            barLayer.position = CGPoint(x: xPosition + barWidth / 2, y: totalHeight / 2)
            barLayer.fillColor = NSColor.white.cgColor
            barLayer.backgroundColor = NSColor.white.cgColor
            barLayer.allowsGroupOpacity = false
            barLayer.masksToBounds = true
            let path = NSBezierPath(
                roundedRect: CGRect(x: 0, y: 0, width: barWidth, height: totalHeight),
                xRadius: barWidth / 2,
                yRadius: barWidth / 2
            )
            barLayer.path = path.cgPath
            barLayer.transform = CATransform3DMakeScale(1, 0.35, 1)
            barLayers.append(barLayer)
            layer?.addSublayer(barLayer)
        }
        CATransaction.commit()
    }

    private func observeSystemPolicy() {
        let monitor = SystemDisplayVisibilityMonitor.shared
        Publishers.CombineLatest4(
            monitor.$isScreenSleeping,
            monitor.$isScreenLocked,
            monitor.$reduceMotionEnabled,
            monitor.$isLowPowerModeEnabled
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.syncAnimationState(forceRebuild: true)
        }
        .store(in: &policyCancellables)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = windowOcclusionObserver {
            NotificationCenter.default.removeObserver(obs)
            windowOcclusionObserver = nil
        }
        if let win = window {
            windowOcclusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                self?.syncAnimationState(forceRebuild: false)
            }
        }
        syncAnimationState(forceRebuild: false)
    }

    private var isVisuallyActive: Bool {
        guard let win = window, win.isVisible else { return false }
        if !win.occlusionState.contains(.visible) { return false }
        if isHiddenOrHasHiddenAncestor { return false }
        return !SystemDisplayVisibilityMonitor.shared.shouldPauseVisibleAnimations
    }

    func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else {
            // Re-validate visibility in case window visibility changed
            syncAnimationState(forceRebuild: false)
            return
        }
        isPlaying = playing
        syncAnimationState(forceRebuild: false)
    }

    private func syncAnimationState(forceRebuild: Bool) {
        let monitor = SystemDisplayVisibilityMonitor.shared
        guard isPlaying, isVisuallyActive else {
            stopAnimating(resetToIdle: true)
            return
        }

        if monitor.reduceMotionEnabled {
            stopAnimating(resetToIdle: false)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, barLayer) in barLayers.enumerated() {
                let scale = Self.staticReduceMotionScales[i % Self.staticReduceMotionScales.count]
                barLayer.transform = CATransform3DMakeScale(1, scale, 1)
            }
            CATransaction.commit()
            return
        }

        if isAnimatingLayers && !forceRebuild {
            return
        }

        startKeyframeAnimations(lowPower: monitor.isLowPowerModeEnabled)
    }

    private func startKeyframeAnimations(lowPower: Bool) {
        let monitor = SystemDisplayVisibilityMonitor.shared
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, barLayer) in barLayers.enumerated() {
            barLayer.removeAnimation(forKey: "scaleYKeyframes")
            let values = Self.barKeyframeValues[i % Self.barKeyframeValues.count]
            let duration = Self.barDurations[i % Self.barDurations.count]

            let anim = CAKeyframeAnimation(keyPath: "transform.scale.y")
            anim.values = values
            let stepCount = max(1, values.count - 1)
            anim.keyTimes = (0 ... stepCount).map { NSNumber(value: Double($0) / Double(stepCount)) }
            anim.timingFunctions = Array(repeating: timing, count: stepCount)
            anim.duration = duration
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timeOffset = monitor.alignedTimeOffset(forDuration: duration)
            if #available(macOS 13.0, *) {
                if lowPower {
                    anim.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 20, preferred: 18)
                } else {
                    anim.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 24)
                }
            }
            barLayer.add(anim, forKey: "scaleYKeyframes")
        }
        CATransaction.commit()

        isAnimatingLayers = true
        RuntimeDiagnostics.shared.registerDecorativeAnimation(diagnosticsId)
    }

    private func stopAnimating(resetToIdle: Bool) {
        if isAnimatingLayers || resetToIdle {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for barLayer in barLayers {
                barLayer.removeAllAnimations()
                if resetToIdle {
                    barLayer.transform = CATransform3DMakeScale(1, 0.35, 1)
                }
            }
            CATransaction.commit()
        }
        isAnimatingLayers = false
        RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
    }
}

struct AudioSpectrumView: NSViewRepresentable {
    @Binding var isPlaying: Bool

    func makeNSView(context: Context) -> AudioSpectrum {
        let spectrum = AudioSpectrum()
        spectrum.setPlaying(isPlaying)
        return spectrum
    }

    func updateNSView(_ nsView: AudioSpectrum, context: Context) {
        nsView.setPlaying(isPlaying)
    }

    static func dismantleNSView(_ nsView: AudioSpectrum, coordinator: ()) {
        nsView.setPlaying(false)
    }
}

#Preview {
    AudioSpectrumView(isPlaying: .constant(true))
        .frame(width: 16, height: 20)
        .padding()
}

import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

// MARK: - Core Animation HUD Layer Views (Zero SwiftUI Per-Frame Layout)

struct HudOrbitalArcLayerView: NSViewRepresentable {
    let slotId: String
    let nsColor: NSColor
    let isActive: Bool

    func makeNSView(context: Context) -> HudOrbitalArcNSView {
        let view = HudOrbitalArcNSView(slotId: slotId)
        view.configure(color: nsColor, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: HudOrbitalArcNSView, context: Context) {
        nsView.configure(color: nsColor, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: HudOrbitalArcNSView, coordinator: ()) {
        nsView.teardown()
    }

    final class HudOrbitalArcNSView: NSView {
        private let diagnosticsId: String
        private let rotatingContainer = CALayer()
        private let gradientLayer = CAGradientLayer()
        private let maskShapeLayer = CAShapeLayer()
        private var currentColor: NSColor = .systemCyan
        private var desiredActive: Bool = false
        private var isSpinning: Bool = false
        private var lastBoundsSize: CGSize = .zero
        private var lastScale: CGFloat = 0
        private var policyCancellables = Set<AnyCancellable>()

        private static let rotationDuration: CFTimeInterval = 360.0 / 210.0 // ~1.7142857s (exact 210°/s)
        private static let arcFraction: CGFloat = 0.28
        private static let strokeLineWidth: CGFloat = 2.2

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        init(slotId: String) {
            self.diagnosticsId = "hud.orbit.\(slotId)"
            super.init(frame: NSRect(x: 0, y: 0, width: 35, height: 35))
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            setupLayers()
            observePolicy()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) not supported")
        }

        deinit {
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }

        private func setupLayers() {
            guard let root = layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.masksToBounds = false
            root.allowsEdgeAntialiasing = true

            rotatingContainer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            rotatingContainer.allowsEdgeAntialiasing = true
            rotatingContainer.isGeometryFlipped = true

            gradientLayer.type = .conic
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
            gradientLayer.allowsEdgeAntialiasing = true

            maskShapeLayer.fillColor = nil
            maskShapeLayer.strokeColor = NSColor.white.cgColor
            maskShapeLayer.lineWidth = Self.strokeLineWidth
            maskShapeLayer.lineCap = .round
            maskShapeLayer.allowsEdgeAntialiasing = true

            gradientLayer.mask = maskShapeLayer
            rotatingContainer.addSublayer(gradientLayer)
            root.addSublayer(rotatingContainer)
            CATransaction.commit()
        }

        private func observePolicy() {
            let monitor = SystemDisplayVisibilityMonitor.shared
            Publishers.CombineLatest4(
                monitor.$isScreenSleeping,
                monitor.$isScreenLocked,
                monitor.$reduceMotionEnabled,
                monitor.$isLowPowerModeEnabled
            )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.syncAnimation(forceRebuild: true)
            }
            .store(in: &policyCancellables)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateGeometryIfNeeded()
        }

        override func layout() {
            super.layout()
            updateGeometryIfNeeded()
        }

        private func updateGeometryIfNeeded() {
            let size = bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            guard size != lastBoundsSize || scale != lastScale else { return }
            lastBoundsSize = size
            lastScale = scale

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let rect = CGRect(origin: .zero, size: size)
            rotatingContainer.bounds = rect
            rotatingContainer.position = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
            rotatingContainer.contentsScale = scale

            gradientLayer.frame = rect
            gradientLayer.contentsScale = scale

            maskShapeLayer.frame = rect
            maskShapeLayer.contentsScale = scale

            let radius = max(1.0, min(size.width, size.height) / 2.0 - Self.strokeLineWidth / 2.0)
            let path = CGMutablePath()
            path.addArc(
                center: CGPoint(x: size.width / 2.0, y: size.height / 2.0),
                radius: radius,
                startAngle: 0,
                endAngle: Self.arcFraction * 2.0 * .pi,
                clockwise: false
            )
            maskShapeLayer.path = path
            CATransaction.commit()
        }

        func configure(color: NSColor, isActive: Bool) {
            let colorChanged = (color != currentColor)
            currentColor = color
            desiredActive = isActive

            if colorChanged || gradientLayer.colors == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let resolved = color.usingColorSpace(.sRGB) ?? color
                let clear = resolved.withAlphaComponent(0.0).cgColor
                let peak = resolved.withAlphaComponent(0.95).cgColor
                // Match SwiftUI AngularGradient([0.0, 0.95]) across the 28% visible arc smoothly
                gradientLayer.colors = [clear, peak, peak, clear]
                gradientLayer.locations = [0.0, NSNumber(value: Double(Self.arcFraction)), NSNumber(value: Double(Self.arcFraction) + 0.02), 1.0]
                CATransaction.commit()
            }

            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        func teardown() {
            desiredActive = false
            removeSpinAnimation()
        }

        private func syncAnimation(forceRebuild: Bool) {
            let monitor = SystemDisplayVisibilityMonitor.shared
            let canShow = desiredActive && window != nil && !monitor.shouldPauseVisibleAnimations

            guard canShow else {
                removeSpinAnimation()
                return
            }

            if monitor.reduceMotionEnabled {
                removeSpinAnimation()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rotatingContainer.transform = CATransform3DIdentity
                CATransaction.commit()
                return
            }

            if isSpinning && !forceRebuild {
                return
            }

            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = Double.pi * 2.0
            anim.duration = Self.rotationDuration
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timeOffset = monitor.alignedTimeOffset(forDuration: Self.rotationDuration)
            if #available(macOS 13.0, *), monitor.isLowPowerModeEnabled {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rotatingContainer.removeAnimation(forKey: "orbitalSpin")
            rotatingContainer.add(anim, forKey: "orbitalSpin")
            CATransaction.commit()

            isSpinning = true
            RuntimeDiagnostics.shared.registerDecorativeAnimation(diagnosticsId)
        }

        private func removeSpinAnimation() {
            if isSpinning {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rotatingContainer.removeAnimation(forKey: "orbitalSpin")
                CATransaction.commit()
                isSpinning = false
            }
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }
    }
}

struct HudBreathingDotLayerView: NSViewRepresentable {
    let nsColor: NSColor
    let isActive: Bool

    func makeNSView(context: Context) -> HudBreathingDotNSView {
        let view = HudBreathingDotNSView()
        view.configure(color: nsColor, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: HudBreathingDotNSView, context: Context) {
        nsView.configure(color: nsColor, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: HudBreathingDotNSView, coordinator: ()) {
        nsView.teardown()
    }

    final class HudBreathingDotNSView: NSView {
        private let diagnosticsId = "hud.breath.dot"
        private let dotLayer = CALayer()
        private var currentColor: NSColor = .systemCyan
        private var desiredActive: Bool = false
        private var isBreathing: Bool = false
        private var lastBoundsSize: CGSize = .zero
        private var policyCancellables = Set<AnyCancellable>()

        private static let breathingPeriod: CFTimeInterval = (2.0 * Double.pi) / 4.2 // ~1.4959965s
        private static let sineKeyframes: [Double] = {
            let steps = 24
            return (0 ... steps).map { idx in
                let phase = (Double(idx) / Double(steps)) * 2.0 * Double.pi
                return 0.55 + 0.45 * sin(phase)
            }
        }()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            setupLayers()
            observePolicy()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) not supported")
        }

        deinit {
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }

        private func setupLayers() {
            guard let root = layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.masksToBounds = false
            dotLayer.masksToBounds = false
            dotLayer.shadowOpacity = 1.0
            dotLayer.shadowRadius = 3.0
            dotLayer.shadowOffset = .zero
            root.addSublayer(dotLayer)
            CATransaction.commit()
        }

        private func observePolicy() {
            let monitor = SystemDisplayVisibilityMonitor.shared
            Publishers.CombineLatest4(
                monitor.$isScreenSleeping,
                monitor.$isScreenLocked,
                monitor.$reduceMotionEnabled,
                monitor.$isLowPowerModeEnabled
            )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.syncAnimation(forceRebuild: true)
            }
            .store(in: &policyCancellables)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        override func layout() {
            super.layout()
            updateGeometryIfNeeded()
        }

        private func updateGeometryIfNeeded() {
            let size = bounds.size
            guard size.width > 0, size.height > 0, size != lastBoundsSize else { return }
            lastBoundsSize = size
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.frame = CGRect(origin: .zero, size: size)
            dotLayer.cornerRadius = min(size.width, size.height) / 2.0
            dotLayer.contentsScale = scale
            CATransaction.commit()
        }

        func configure(color: NSColor, isActive: Bool) {
            let colorChanged = (color != currentColor)
            currentColor = color
            desiredActive = isActive

            if colorChanged || dotLayer.backgroundColor == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let resolved = color.usingColorSpace(.sRGB) ?? color
                dotLayer.backgroundColor = resolved.cgColor
                dotLayer.shadowColor = resolved.withAlphaComponent(0.85).cgColor
                CATransaction.commit()
            }

            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        func teardown() {
            desiredActive = false
            removeBreathAnimation()
        }

        private func syncAnimation(forceRebuild: Bool) {
            let monitor = SystemDisplayVisibilityMonitor.shared
            let canShow = desiredActive && window != nil && !monitor.shouldPauseVisibleAnimations

            guard canShow else {
                removeBreathAnimation()
                return
            }

            if monitor.reduceMotionEnabled {
                removeBreathAnimation()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dotLayer.opacity = 0.92
                CATransaction.commit()
                return
            }

            if isBreathing && !forceRebuild {
                return
            }

            let anim = CAKeyframeAnimation(keyPath: "opacity")
            anim.values = Self.sineKeyframes
            let count = max(1, Self.sineKeyframes.count - 1)
            anim.keyTimes = (0 ... count).map { NSNumber(value: Double($0) / Double(count)) }
            anim.calculationMode = .linear
            anim.duration = Self.breathingPeriod
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timeOffset = monitor.alignedTimeOffset(forDuration: Self.breathingPeriod)
            if #available(macOS 13.0, *), monitor.isLowPowerModeEnabled {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 20, preferred: 15)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.removeAnimation(forKey: "breathOpacity")
            dotLayer.add(anim, forKey: "breathOpacity")
            CATransaction.commit()

            isBreathing = true
            RuntimeDiagnostics.shared.registerDecorativeAnimation(diagnosticsId)
        }

        private func removeBreathAnimation() {
            if isBreathing {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dotLayer.removeAnimation(forKey: "breathOpacity")
                dotLayer.opacity = 0.85
                CATransaction.commit()
                isBreathing = false
            }
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }
    }
}

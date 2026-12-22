import Defaults
import SwiftUI

// MARK: - Smooth Morphing Floating-Capsule <-> Top-Notch Shape

struct LingYuMorphingNotchShape: Shape {
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var flareProgress: CGFloat // 0 = floating rounded capsule, 1 = top-flush concave notch
    var topInset: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(topCornerRadius, bottomCornerRadius),
                AnimatablePair(flareProgress, topInset)
            )
        }
        set {
            topCornerRadius = newValue.first.first
            bottomCornerRadius = newValue.first.second
            flareProgress = newValue.second.first
            topInset = newValue.second.second
        }
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    func path(in rect: CGRect) -> Path {
        let t = max(0, min(1, flareProgress))
        let y0 = topInset
        let availH = max(2, rect.height - y0)
        let rCap = min(bottomCornerRadius, availH / 2, rect.width / 2)
        let rBot = lerp(rCap, min(bottomCornerRadius, availH / 2), t)
        let rTop = topCornerRadius

        let xL = lerp(rect.minX, rect.minX + rTop, t)
        let xR = lerp(rect.maxX, rect.maxX - rTop, t)

        let tlStart = CGPoint(x: lerp(rect.minX + rCap, rect.minX, t), y: lerp(y0, rect.minY, t))
        let tlCtrl  = CGPoint(x: lerp(rect.minX, rect.minX + rTop, t), y: lerp(y0, rect.minY, t))
        let tlEnd   = CGPoint(x: xL, y: lerp(y0 + rCap, rect.minY + rTop, t))

        let trStart = CGPoint(x: xR, y: lerp(y0 + rCap, rect.minY + rTop, t))
        let trCtrl  = CGPoint(x: lerp(rect.maxX, rect.maxX - rTop, t), y: lerp(y0, rect.minY, t))
        let trEnd   = CGPoint(x: lerp(rect.maxX - rCap, rect.maxX, t), y: lerp(y0, rect.minY, t))

        var path = Path()
        path.move(to: tlStart)
        path.addQuadCurve(to: tlEnd, control: tlCtrl)
        path.addLine(to: CGPoint(x: xL, y: rect.maxY - rBot))
        path.addQuadCurve(to: CGPoint(x: xL + rBot, y: rect.maxY), control: CGPoint(x: xL, y: rect.maxY))
        path.addLine(to: CGPoint(x: xR - rBot, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: xR, y: rect.maxY - rBot), control: CGPoint(x: xR, y: rect.maxY))
        path.addLine(to: trStart)
        path.addQuadCurve(to: trEnd, control: trCtrl)
        path.closeSubpath()
        return path
    }
}

// MARK: - Surface Material, Symmetric Dual Sub-Islands & Customizable Micro-Widgets

struct NotchSurfaceBackground: View {
    let material: NotchSurfaceMaterial
    let isOpen: Bool

    var body: some View {
        ZStack {
            // Single stable SwiftUI native material identity: clips smoothly at 120fps with NotchShape
            // during open/close springs (zero AppKit NSVisualEffectView boxy corners or rectangular ghosting).
            Rectangle()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .opacity(isOpen && material != .pure ? 1.0 : 0.0)

            LinearGradient(
                colors: scrimColors,
                startPoint: .top,
                endPoint: .bottom
            )

            // iOS 26 Liquid Glass top-leading specular sheen
            RadialGradient(
                colors: [
                    Color.white.opacity(isOpen && material == .liquid ? 0.13 : (isOpen && material == .smoked ? 0.05 : 0.0)),
                    Color.clear
                ],
                center: .topLeading,
                startRadius: 4,
                endRadius: 280
            )
        }
    }

    private var scrimColors: [Color] {
        guard isOpen else {
            return [.black, .black, .black]
        }
        switch material {
        case .pure:
            return [.black, .black, .black]
        case .smoked:
            return [
                Color.black.opacity(0.95),
                Color.black.opacity(0.76),
                Color(red: 0.04, green: 0.05, blue: 0.08).opacity(0.64)
            ]
        case .liquid:
            return [
                Color.black.opacity(0.88),
                Color(red: 0.06, green: 0.08, blue: 0.13).opacity(0.50),
                Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.38)
            ]
        }
    }
}

struct NotchBlurScaleRevealModifier: ViewModifier {
    @State private var revealed: Bool = false

    func body(content: Content) -> some View {
        let reduceMotion = SystemDisplayVisibilityMonitor.shared.reduceMotionEnabled
        content
            .scaleEffect(revealed || reduceMotion ? 1.0 : 0.96, anchor: .top)
            .blur(radius: revealed || reduceMotion ? 0 : 4.0)
            .opacity(revealed || reduceMotion ? 1.0 : 0.0)
            .onAppear {
                if reduceMotion {
                    revealed = true
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        revealed = true
                    }
                }
            }
    }
}

struct ClosedSubIslandShellModifier: ViewModifier {
    let enableAmbientGlow: Bool
    let ambientGlowColor: Color
    let enableShadow: Bool

    func body(content: Content) -> some View {
        let material = Defaults[.notchSurfaceMaterial]
        content
            .background {
                ZStack {
                    if material != .pure {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .environment(\.colorScheme, .dark)
                    }
                    Capsule()
                        .fill(
                            material == .pure
                                ? Color.black
                                : (material == .liquid
                                    ? Color(red: 0.05, green: 0.07, blue: 0.12).opacity(0.66)
                                    : Color.black.opacity(0.82))
                        )
                }
            }
            .overlay {
                ZStack {
                    LinearGradient(
                        colors: [
                            ambientGlowColor.opacity(0.0),
                            ambientGlowColor.opacity(0.14),
                            ambientGlowColor.opacity(0.24)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    RadialGradient(
                        colors: [ambientGlowColor.opacity(0.22), ambientGlowColor.opacity(0.0)],
                        center: .leading,
                        startRadius: 2,
                        endRadius: 120
                    )
                    Capsule()
                        .stroke(
                            LinearGradient(
                                colors: [
                                    ambientGlowColor.opacity(0.32),
                                    ambientGlowColor.opacity(0.16),
                                    ambientGlowColor.opacity(0.56)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.35
                        )
                }
                .opacity(enableAmbientGlow ? 1.0 : 0.0)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.45), value: enableAmbientGlow)
                .animation(.easeInOut(duration: 0.45), value: ambientGlowColor)
            }
            .overlay {
                if !enableAmbientGlow {
                    Capsule()
                        .stroke(
                            IslandStyle.liquidGlassBorder(
                                topLeadingOpacity: material == .liquid ? 0.38 : 0.22,
                                midOpacity: 0.06,
                                bottomTrailingOpacity: material == .liquid ? 0.20 : 0.14
                            ),
                            lineWidth: 1.15
                        )
                        .allowsHitTesting(false)
                }
            }
            .clipShape(Capsule())
            .shadow(
                color: enableShadow ? .black.opacity(0.46) : .clear,
                radius: 6,
                x: 0,
                y: 3
            )
    }
}

//
//  MarqueeTextView.swift
//  boringNotch
//
//  Created by Richard Kunkli on 08/08/2024.
//

import SwiftUI

struct SizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

struct MeasureSizeModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background(GeometryReader { geometry in
            Color.clear.preference(key: SizePreferenceKey.self, value: geometry.size)
        })
    }
}

struct MarqueeText: View {
    @Binding var text: String
    let font: Font
    let nsFont: NSFont.TextStyle
    let textColor: Color
    let backgroundColor: Color
    let minDuration: Double
    let frameWidth: CGFloat
    
    @State private var animate = false
    @State private var textSize: CGSize = .zero
    @State private var offset: CGFloat = 0
    
    init(_ text: Binding<String>, font: Font = .body, nsFont: NSFont.TextStyle = .body, textColor: Color = .primary, backgroundColor: Color = .clear, minDuration: Double = 3.0, frameWidth: CGFloat = 200) {
        _text = text
        self.font = font
        self.nsFont = nsFont
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.minDuration = minDuration
        self.frameWidth = frameWidth
    }
    
    private var needsScrolling: Bool {
        textSize.width > frameWidth
    }
    
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                HStack(spacing: 20) {
                    Text(text)
                    Text(text)
                        .opacity(needsScrolling ? 1 : 0)
                }
                .id(text)
                .font(font)
                .foregroundColor(textColor)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: self.animate ? offset : 0)
                .animation(
                    self.animate ?
                        .linear(duration: Double(textSize.width / 30))
                        .delay(minDuration)
                        .repeatForever(autoreverses: false) : .none,
                    value: self.animate
                )
                .background(backgroundColor)
                .modifier(MeasureSizeModifier())
                .onPreferenceChange(SizePreferenceKey.self) { size in
                    self.textSize = CGSize(width: size.width / 2, height: NSFont.preferredFont(forTextStyle: nsFont).pointSize)
                    self.animate = false
                    self.offset = 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01){
                        if needsScrolling {
                            self.animate = true
                            self.offset = -(textSize.width + 10)
                            
                        }
                    }
                }
            }
            .frame(width: frameWidth, alignment: .leading)
            .clipped()
        }
        .frame(height: textSize.height * 1.3)
        
    }
}

/// Phase 2 smooth closed-notch lyrics marquee with horizontal fade-edge mask.
/// - Short lines stay centered with zero animation/mask overhead.
/// - Long lines hold 0.6s at start, then sweep smoothly at adaptive speed (28-55 pt/s) to the end and rest.
/// - Instantly falls back to standard single-line ellipsis when `marqueeEnabled` is false.
struct ClosedLyricsMarqueeView: View {
    let text: String
    let fontSize: CGFloat
    let fontWeight: Font.Weight
    let textColor: Color
    let containerWidth: CGFloat
    let lineDuration: Double
    let marqueeEnabled: Bool

    @State private var scrollOffset: CGFloat = 0

    private var nsFontWeight: NSFont.Weight {
        switch fontWeight {
        case .bold: return .bold
        case .semibold: return .semibold
        case .medium: return .medium
        default: return .regular
        }
    }

    private var measuredWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize, weight: nsFontWeight)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private var shouldScroll: Bool {
        marqueeEnabled && containerWidth > 40 && measuredWidth > (containerWidth - 8)
    }

    var body: some View {
        let fadePad: CGFloat = 12
        let overflow = max(0, measuredWidth - max(20, containerWidth - fadePad * 2))

        Group {
            if shouldScroll && overflow > 2 {
                ZStack(alignment: .leading) {
                    Text(text)
                        .font(.system(size: fontSize, weight: fontWeight))
                        .foregroundStyle(textColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: fadePad - scrollOffset)
                }
                .frame(width: containerWidth, alignment: .leading)
                .clipped()
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: min(0.16, fadePad / max(1, containerWidth))),
                            .init(color: .black, location: max(0.84, 1.0 - fadePad / max(1, containerWidth))),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .task(id: "\(text)|\(Int(containerWidth))|\(marqueeEnabled)") {
                    scrollOffset = 0
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }

                    let available = max(1.2, lineDuration - 1.1)
                    let speed = min(55.0, max(28.0, Double(overflow) / available))
                    let duration = max(0.9, Double(overflow) / speed)
                    withAnimation(.linear(duration: duration)) {
                        scrollOffset = overflow
                    }
                }
            } else {
                Text(text)
                    .font(.system(size: fontSize, weight: fontWeight))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
                    .truncationMode(.tail)
                    .frame(width: containerWidth, alignment: .center)
            }
        }
    }
}

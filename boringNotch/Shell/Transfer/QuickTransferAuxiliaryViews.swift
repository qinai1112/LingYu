import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Closed-Notch Live Transfer Progress / Arrival Pill

struct QuickTransferProgressBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = QuickTransferManager.shared

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    var body: some View {
        HStack(spacing: 8) {
            if let active = manager.activeTransfer {
                HStack(spacing: 4) {
                    Image(systemName: active.isPhoneToMac ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(active.isPhoneToMac ? .green : Color.effectiveAccent)
                    Text(active.isPhoneToMac ? "快传接收" : "快传发送")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16))
                        Capsule()
                            .fill(active.isPhoneToMac ? Color.green : Color.effectiveAccent)
                            .frame(width: max(6, geo.size.width * CGFloat(active.progress)))
                    }
                }
                .frame(width: 92, height: 5.5)

                Text(active.percentageText)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(width: 34, alignment: .trailing)
            } else if let toast = manager.closedNotchToast {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.green)
                Text(toast)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 210, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: pillHeight, alignment: .center)
    }
}

// MARK: - Focusable NSTextView for Inline Mac -> Phone Text Input

struct FocusableTransferTextView: NSViewRepresentable {
    @Binding var text: String
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = TransferInputTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }

        scrollView.documentView = textView

        DispatchQueue.main.async {
            if let window = textView.window {
                onFocusChange(true)
                window.makeKey()
                window.makeFirstResponder(textView)
            }
        }

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? TransferInputTextView else { return }
        if !textView.hasMarkedText() && textView.string != text {
            textView.string = text
        }
        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: FocusableTransferTextView

        init(_ parent: FocusableTransferTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            if tv.hasMarkedText() { return }
            let value = tv.string
            if parent.text != value {
                parent.text = value
            }
        }
    }

    final class TransferInputTextView: NSTextView {
        var onRequestFocus: (() -> Void)?
        var onLoseFocus: (() -> Void)?
        var onCommandReturn: (() -> Void)?
        var onEscapePressed: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func mouseDown(with event: NSEvent) {
            onRequestFocus?()
            if let window = self.window {
                window.makeKey()
                window.makeFirstResponder(self)
            }
            super.mouseDown(with: event)
        }

        override func becomeFirstResponder() -> Bool {
            onRequestFocus?()
            return super.becomeFirstResponder()
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            onLoseFocus?()
            return result
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 && !hasMarkedText() {
                window?.makeFirstResponder(nil)
                onEscapePressed?()
                return
            }
            if event.keyCode == 36 && event.modifierFlags.contains(.command) && !hasMarkedText() {
                onCommandReturn?()
                return
            }
            super.keyDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.contains(.command),
                  let chars = event.charactersIgnoringModifiers?.lowercased() else {
                return super.performKeyEquivalent(with: event)
            }
            switch chars {
            case "v":
                paste(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "x":
                cut(nil)
                return true
            case "a":
                selectAll(nil)
                return true
            case "z":
                if event.modifierFlags.contains(.shift) {
                    undoManager?.redo()
                } else {
                    undoManager?.undo()
                }
                return true
            default:
                return super.performKeyEquivalent(with: event)
            }
        }
    }
}

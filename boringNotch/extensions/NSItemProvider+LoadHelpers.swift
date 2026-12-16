//
//  NSItemProvider+LoadHelpers.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//


import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension NSItemProvider {
    
    func extractItem() async -> URL? {
        return await loadFileURL(typeIdentifier: UTType.item.identifier)
    }

    
    /// Detects if this is a file dragged from the filesystem
    func extractFileURL() async -> URL? {
        if hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return await loadFileURL(typeIdentifier: UTType.fileURL.identifier)
        }
        return nil
    }
    
    /// Loads a promised / non-fileURL representation (e.g., dragged directly out of WeChat chat window,
    /// Photos, Mail, Safari, or Preview) and immediately copies it into LingYu's temporary storage before
    /// macOS cleans up the system promise file.
    func extractPromisedFileToTemp() async -> URL? {
        let skipped: Set<String> = [
            UTType.fileURL.identifier,
            UTType.url.identifier,
            UTType.utf8PlainText.identifier,
            UTType.plainText.identifier,
            UTType.rtf.identifier,
            UTType.html.identifier
        ]
        // Prefer concrete file/media types before generic data/item
        let preferredTypes: [UTType] = [
            .pdf, .png, .jpeg, .heic, .tiff, .gif, .webP, .image,
            .mpeg4Movie, .quickTimeMovie, .movie, .audio, .archive, .zip, .content
        ]
        var candidateType: String?
        for t in preferredTypes where hasItemConformingToTypeIdentifier(t.identifier) {
            candidateType = t.identifier
            break
        }
        if candidateType == nil {
            candidateType = registeredTypeIdentifiers.first(where: { id in
                !skipped.contains(id) && !id.hasPrefix("com.apple.pasteboard.") && !id.hasPrefix("dyn.")
            })
        }
        if candidateType == nil && hasItemConformingToTypeIdentifier(UTType.item.identifier) {
            // Avoid treating plain text drags as promised binary files
            let isPureText = hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                || hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            if !isPureText {
                candidateType = UTType.item.identifier
            }
        }
        guard let typeId = candidateType else { return nil }

        let suggested = self.suggestedName
        return await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            self.loadFileRepresentation(forTypeIdentifier: typeId) { tempURL, error in
                guard let tempURL, error == nil else {
                    cont.resume(returning: nil)
                    return
                }
                // Must copy synchronously before returning from loadFileRepresentation callback!
                var targetName = tempURL.lastPathComponent
                if let suggested, !suggested.isEmpty {
                    let ext = tempURL.pathExtension
                    let hasExt = !(suggested as NSString).pathExtension.isEmpty
                    targetName = (hasExt || ext.isEmpty) ? suggested : "\(suggested).\(ext)"
                }
                let copied = TemporaryFileStorageService.shared.copyItemToTempSync(from: tempURL, suggestedName: targetName)
                cont.resume(returning: copied)
            }
        }
    }

    /// Loads raw data for the given type identifier
    func loadData() async -> Data? {
        NSLog(String(describing: self.registeredTypeIdentifiers))
        guard hasItemConformingToTypeIdentifier(UTType.data.identifier) else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            loadItem(forTypeIdentifier: UTType.data.identifier, options: nil) { item, error in
                if let error = error {
                    print("Error loading data for type \(UTType.data.identifier): \(error.localizedDescription)")
                    cont.resume(returning: nil)
                    return
                }
                if let url = item as? URL, let data = try? Data(contentsOf: url) {
                    self.suggestedName = self.suggestedName ?? url.lastPathComponent

                    // Only clean up ephemeral SwiftUI filePromise temp files; never delete real user files!
                    if url.absoluteString.contains("com.apple.SwiftUI.filePromises") {
                        let fileManager = FileManager.default
                        let folderURL = url.deletingLastPathComponent()
                        do {
                            try fileManager.removeItem(at: url)
                            let contents = try fileManager.contentsOfDirectory(atPath: folderURL.path)
                            if contents.isEmpty {
                                try fileManager.removeItem(at: folderURL)
                            }
                        } catch {
                            print("Error: \(error.localizedDescription)")
                        }
                    }

                    cont.resume(returning: data)
                } else if let data = item as? Data {
                    cont.resume(returning: data)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Attempts to extract a URL (web link) from the provider
    func extractURL() async -> URL? {
        if self.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await loadURL(typeIdentifier: UTType.url.identifier) {
                //Validate URL
                guard url.scheme != nil else { return nil }
                return url
            }
        }

        return nil
    }

    func extractText() async -> String? {
        let textTypes = [UTType.utf8PlainText.identifier, UTType.plainText.identifier]

        for typeIdentifier in textTypes where self.hasItemConformingToTypeIdentifier(typeIdentifier) {
            if let text = await loadText(typeIdentifier: typeIdentifier) {
                return text
            }
        }

        return nil
    }

    /// Loads a file URL from the provider for the given type identifier.
    func loadFileURL(typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            self.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if let error = error {
                    print("❌ Error loading item for type \(typeIdentifier): \(error.localizedDescription)")
                    cont.resume(returning: nil)
                    return
                }
                var resolvedURL: URL?
                if let url = item as? URL {
                    // Direct URL provided
                    resolvedURL = url
                } else if let data = item as? Data {
                    // Some providers hand out a UTF-8 file URL string, others a bookmark. Prefer parsing string first.
                    if let string = String(data: data, encoding: .utf8) {
                        if let url = URL(string: string) {
                            resolvedURL = url
                        } else if string.hasPrefix("/") {
                            // Plain file system path
                            resolvedURL = URL(fileURLWithPath: string)
                        }
                    }
                    if resolvedURL == nil {
                        // Fallback: try treating the data as a bookmark
                        let bookmark = Bookmark(data: data)
                        resolvedURL = bookmark.resolveURL()
                    }
                } else if let string = item as? String {
                    if let url = URL(string: string) {
                        resolvedURL = url
                    } else if string.hasPrefix("/") {
                        resolvedURL = URL(fileURLWithPath: string)
                    }
                }
                if let url = resolvedURL {
                    resolvedURL = url.normalizedFilePathURL
                }
                cont.resume(returning: resolvedURL)
            }
        }
    }

    /// Loads a URL from the provider for the given type identifier.
    func loadURL(typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            self.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if error != nil {
                    cont.resume(returning: nil)
                    return
                }

                if let url = item as? URL {
                    cont.resume(returning: url)
                } else if let data = item as? Data {
                    if let string = String(data: data, encoding: .utf8) {
                        if let url = URL(string: string) {
                            cont.resume(returning: url)
                            return
                        } else if string.hasPrefix("/") {
                            cont.resume(returning: URL(fileURLWithPath: string))
                            return
                        }
                    }
                    cont.resume(returning: nil)
                } else if let string = item as? String {
                    if let url = URL(string: string) {
                        cont.resume(returning: url)
                    } else if string.hasPrefix("/") {
                        cont.resume(returning: URL(fileURLWithPath: string))
                    } else {
                        cont.resume(returning: nil)
                    }
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Loads text from the provider for the given type identifier.
    func loadText(typeIdentifier: String) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            self.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                if error != nil {
                    cont.resume(returning: nil)
                    return
                }

                if let string = item as? String {
                    cont.resume(returning: string)
                } else if let data = item as? Data,
                          let string = String(data: data, encoding: .utf8) {
                    cont.resume(returning: string)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - macOS 15/26 SwiftUI Drop Helpers (Preserve `public.file-url` & Live Screen-Frame Anchor)

extension DropInfo {
    static let lingyuAcceptedDropTypes: [UTType] = [
        .fileURL, .url, .utf8PlainText, .plainText, .image, .item, .data
    ]

    /// On macOS 15/26, SwiftUI's `itemProviders(for: [.fileURL, ..., .image, .item, .data])`
    /// strips `"public.file-url"` from Finder image/document drags and replaces it with content-only
    /// types like `"public.jpeg"`, forcing a temp copy that loses the source directory.
    /// Querying `[.fileURL]` FIRST (filtering out empty placeholder providers returned for non-file drags)
    /// always preserves the real on-disk file URL while keeping full fallback support for WeChat/Safari/Photos.
    func lingyuPreferredItemProviders() -> [NSItemProvider] {
        let fileURLs = itemProviders(for: [.fileURL]).filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        if !fileURLs.isEmpty {
            return fileURLs
        }
        let images = itemProviders(for: [.image]).filter { !$0.registeredTypeIdentifiers.isEmpty }
        if !images.isEmpty {
            return images
        }
        let urls = itemProviders(for: [.url]).filter { !$0.registeredTypeIdentifiers.isEmpty }
        if !urls.isEmpty {
            return urls
        }
        let texts = itemProviders(for: [.utf8PlainText, .plainText]).filter { !$0.registeredTypeIdentifiers.isEmpty }
        if !texts.isEmpty {
            return texts
        }
        return itemProviders(for: [.item, .data]).filter { !$0.registeredTypeIdentifiers.isEmpty }
    }
}

/// Drop-in `DropDelegate` replacement for closure-based `.onDrop(of:isTargeted:perform:)` that preserves
/// genuine Finder `public.file-url` paths on macOS 15/26 and optionally drives live sub-mode pill hover tracking.
struct LingYuFileDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    var targetView: NotchViews? = nil
    var rejectInternalDrag: Bool = false
    var trackConvertSubModePills: Bool = false
    let onPerform: ([NSItemProvider]) -> Bool

    private var acceptsCurrentDrag: Bool {
        if rejectInternalDrag && SharingStateManager.isInternalFileDragActive {
            return false
        }
        if let targetView {
            return SharingStateManager.shouldAcceptDrop(forTarget: targetView)
        }
        return true
    }

    func validateDrop(info: DropInfo) -> Bool {
        acceptsCurrentDrag
    }

    func dropEntered(info: DropInfo) {
        guard acceptsCurrentDrag else {
            isTargeted = false
            return
        }
        isTargeted = true
        if trackConvertSubModePills {
            let pt = NSEvent.mouseLocation
            Task { @MainActor in
                FileConverterManager.shared.handleDragScreenLocation(pt)
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard acceptsCurrentDrag else {
            isTargeted = false
            return DropProposal(operation: .cancel)
        }
        isTargeted = true
        if trackConvertSubModePills {
            let pt = NSEvent.mouseLocation
            Task { @MainActor in
                FileConverterManager.shared.handleDragScreenLocation(pt)
            }
        }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard acceptsCurrentDrag else { return false }
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        if SharingStateManager.isInternalFileDragActive {
            SharingStateManager.internalDropConsumedInternally = true
        }
        return onPerform(providers)
    }
}

/// Non-interactive transparent `NSView` anchor that lets managers query a SwiftUI control's exact live
/// on-screen `CGRect` via `window.convertToScreen(view.convert(view.bounds, to: nil))` during active drags.
struct ScreenAnchorView: NSViewRepresentable {
    let onAttach: @MainActor (NSView) -> Void

    final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> PassThroughView {
        let v = PassThroughView()
        v.wantsLayer = false
        onAttach(v)
        return v
    }

    func updateNSView(_ nsView: PassThroughView, context: Context) {
        onAttach(nsView)
    }
}

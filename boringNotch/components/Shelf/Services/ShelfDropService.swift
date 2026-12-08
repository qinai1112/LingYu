//
//  ShelfDropService.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-26.
//

import AppKit
import Foundation
import UniformTypeIdentifiers

struct ShelfDropService {
    static func items(from providers: [NSItemProvider]) async -> [ShelfItem] {
        var results: [ShelfItem] = []

        for provider in providers {
            if let item = await processProvider(provider) {
                results.append(item)
            }
        }

        return results
    }
    
    private static func processProvider(_ provider: NSItemProvider) async -> ShelfItem? {
        if let actualFileURL = await provider.extractFileURL() {
            if let item = await createFileShelfItem(for: actualFileURL) {
                return item
            }
        }

        if let url = await provider.extractURL() {
            if url.isFileURL {
                if let item = await createFileShelfItem(for: url) {
                    return item
                }
            } else {
                return await ShelfItem(kind: .link(url: url), isTemporary: false)
            }
        }

        if let promisedTempURL = await provider.extractPromisedFileToTemp() {
            if let bookmark = createBookmark(for: promisedTempURL) {
                return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: true)
            }
        }

        if let text = await provider.extractText() {
            return await ShelfItem(kind: .text(string: text), isTemporary: false)
        }

        if let data = await provider.loadData() {
            if let tempDataURL = await TemporaryFileStorageService.shared.createTempFile(for: .data(data, suggestedName: provider.suggestedName)),
               let bookmark = createBookmark(for: tempDataURL) {
                return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: true)
            }
            return nil
        }

        if let fileURL = await provider.extractItem() {
            if let item = await createFileShelfItem(for: fileURL) {
                return item
            }
        }

        return nil
    }

    /// Creates a ShelfItem for a local file URL, gracefully falling back from RW bookmark -> RO bookmark
    /// -> local temporary copy inside LingYu's sandbox container so WeChat/QQ/read-only/container files never drop silently.
    private static func createFileShelfItem(for rawURL: URL) async -> ShelfItem? {
        let url = rawURL.normalizedFilePathURL
        if let bookmark = createBookmark(for: url) {
            return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: false)
        }
        // Fallback: if ScopedBookmarkAgent refuses even a read-only bookmark (e.g., transient or cross-container path),
        // copy the readable file into our sandbox temporary storage while the drag extension is still active.
        if let copiedURL = await TemporaryFileStorageService.shared.copyItemToTemp(from: url),
           let bookmark = createBookmark(for: copiedURL) {
            return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: true)
        }
        return nil
    }

    private static func createBookmark(for url: URL) -> Data? {
        return (try? Bookmark(url: url))?.data
    }
}


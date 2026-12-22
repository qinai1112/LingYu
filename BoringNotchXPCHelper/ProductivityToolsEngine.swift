//
//  ProductivityToolsEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed macOS engines for:
//  1. Long-Task CLI Wrapper (~/.zshrc lyrun installer, zero-argument privacy, heartbeat renew)
//  2. Smart File Processing (Clop-style target-size binary-search compression, resolution-first,
//     EXIF strip with upright orientation, batch resize, batch rename, format convert & clean ZIP)
//  3. Full Offline PDF Toolbox (native PDFKit + CoreGraphics: merge, visual page reorder/rotate/
//     delete/split, offline compression, blank-page detector, diagonal text watermark, decrypt)
//  4. Fast Global File Search (unsandboxed Spotlight mdfind, zero background indexing)
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - BoringNotchXPCHelper Protocol Conformance

extension BoringNotchXPCHelper {
    @objc func getLongTaskWrapperStatus(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            reply(LongTaskZshWrapperEngine.isInstalled())
        }
    }

    @objc func installLongTaskWrapper(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(LongTaskZshWrapperEngine.install())
        }
    }

    @objc func uninstallLongTaskWrapper(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(LongTaskZshWrapperEngine.uninstall())
        }
    }

    @objc func startSmartFileProcess(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(SmartFileProcessEngine.shared.startJob(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func getSmartFileProcessStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(SmartFileProcessEngine.shared.getStatus(jobId: jobId))
    }

    @objc func cancelSmartFileProcess(_ jobId: String, with reply: @escaping (Bool) -> Void) {
        reply(SmartFileProcessEngine.shared.cancelJob(jobId: jobId))
    }

    @objc func inspectPdfDocument(_ path: String, password: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(PdfToolboxEngine.shared.inspectDocument(path: path, password: password))
        }
    }

    @objc func detectBlankPdfPages(_ path: String, password: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(PdfToolboxEngine.shared.detectBlankPages(path: path, password: password))
        }
    }

    @objc func startPdfToolboxJob(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(PdfToolboxEngine.shared.startJob(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func getPdfToolboxStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(PdfToolboxEngine.shared.getStatus(jobId: jobId))
    }

    @objc func searchSpotlightFiles(_ query: String, category: String, limit: Int, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(FastSpotlightSearchEngine.search(query: query, category: category, limit: limit))
        }
    }
}

//
//  TemporaryFileStorageService.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//

import Foundation
import AppKit
import UniformTypeIdentifiers

enum TempFileType {
    case data(Data, suggestedName: String?)
    case text(String)
    case url(URL)
}

class TemporaryFileStorageService {
    static let shared = TemporaryFileStorageService()
    
    // MARK: - Public Interface
    
    /// Creates a temporary file and tracks it for manual cleanup
    func createTempFile(for type: TempFileType) async -> URL? {
        return await withCheckedContinuation { continuation in
            let result = createTempFile(for: type)
            continuation.resume(returning: result)
        }
    }
    
    /// Copies an existing local file or folder into a unique sandbox temporary directory (zero-RAM copy).
    /// Used as a safe fallback for cross-container / promised / read-only files that cannot be bookmarked in place.
    func copyItemToTemp(from sourceURL: URL, suggestedName: String? = nil) async -> URL? {
        return await withCheckedContinuation { continuation in
            let result = copyItemToTempSync(from: sourceURL, suggestedName: suggestedName)
            continuation.resume(returning: result)
        }
    }

    func copyItemToTempSync(from sourceURL: URL, suggestedName: String? = nil) -> URL? {
        let targetSrc = sourceURL.normalizedFilePathURL
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        let dirURL = tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let rawName = (suggestedName?.isEmpty == false) ? suggestedName! : targetSrc.lastPathComponent
        let cleanName = rawName.isEmpty ? "file.dat" : (rawName as NSString).lastPathComponent
        let destURL = dirURL.appendingPathComponent(cleanName)

        return targetSrc.accessSecurityScopedResource { accessibleSrc in
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try fm.copyItem(at: accessibleSrc, to: destURL)
                // Make single copied file owner-writable so bookmark/cleanup never hit 0444 permission issues
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: destURL.path, isDirectory: &isDir), !isDir.boolValue {
                    try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destURL.path)
                }
                return destURL
            } catch {
                try? fm.removeItem(at: dirURL)
                print("❌ Failed to copy item to temp from \(accessibleSrc.path): \(error.localizedDescription)")
                return nil
            }
        }
    }

    func removeTemporaryFileIfNeeded(at url: URL) {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory())

        guard url.path.hasPrefix(tempDirectory.path) else {
            print("Attempted to remove temporary file outside temp directory: \(url.path)")
            return
        }

        let folderURL = url.deletingLastPathComponent()

        do {
            try FileManager.default.removeItem(at: url)
            print("Deleted file: \(url.path)")

            let contents = try FileManager.default.contentsOfDirectory(atPath: folderURL.path)
            if contents.isEmpty {
                try FileManager.default.removeItem(at: folderURL)
                print("Folder was empty, deleted folder: \(folderURL.path)")
            } else {
                print("Folder not deleted — it still contains \(contents.count) item(s).")
            }

        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Private Implementation
    
    private func createTempFile(for type: TempFileType) -> URL? {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        let uuid = UUID().uuidString
        
        switch type {
        case .data(let data, let suggestedName):
            let filename = suggestedName ?? ".dat"
            let dirURL = tempDir.appendingPathComponent(uuid, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent(filename)
            
            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try data.write(to: fileURL)
                return fileURL
            } catch {
                print("Error: \(error)")
                return nil
            }
            
        case .text(let string):
            let filename = "\(uuid).txt"
            let dirURL = tempDir.appendingPathComponent(uuid, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent(filename)
            
            guard let data = string.data(using: .utf8) else {
                print("❌ Failed to convert text to data")
                return nil
            }
            
            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try data.write(to: fileURL)
                return fileURL
            } catch {
                print("Error: \(error)")
                return nil
            }
            
        case .url(let url):
            let filename = "\(url.host ?? uuid).webloc"
            let dirURL = tempDir.appendingPathComponent(uuid, isDirectory: true)
            let fileURL = dirURL.appendingPathComponent(filename)
            
            let weblocContent = createWeblocContent(for: url)
            guard let data = weblocContent.data(using: String.Encoding.utf8) else {
                print("❌ Failed to create webloc data")
                return nil
            }
            
            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try data.write(to: fileURL)
                return fileURL
            } catch {
                print("Error: \(error)")
                return nil
            }
        }
    }
    
    private func createFile(at url: URL, data: Data) -> URL? {
        do {
            try data.write(to: url)
            return url
        } catch {
            print("❌ Failed to create temp file at \(url.path): \(error)")
            return nil
        }
    }
    func createZip(from urls: [URL], suggestedName: String? = nil) async -> URL? {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        let uuid = UUID().uuidString
        let workingDir = tempDir.appendingPathComponent("zip_\(uuid)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
        } catch {
            print("❌ Failed to create zip working directory: \(error)")
            return nil
        }

        // Helper to run zip process
        func runZip(arguments: [String], currentDirectory: URL) -> Bool {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proc.arguments = arguments
            proc.currentDirectoryURL = currentDirectory
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            } catch {
                print("❌ Failed to run zip: \(error)")
                return false
            }
        }

        // Always copy source item(s) into LingYu's own sandbox workingDir before invoking /usr/bin/zip.
        // In App Sandbox, chdir'ing into a file's external parent directory (e.g. WeChat container) fails with EACCES.
        var copiedNames: [String] = []
        for src in urls {
            let safeSrc = src.normalizedFilePathURL
            let baseName = safeSrc.lastPathComponent
            let targetName: String
            let destCandidate = workingDir.appendingPathComponent(baseName)
            if FileManager.default.fileExists(atPath: destCandidate.path) {
                targetName = "\(UUID().uuidString.prefix(6))_\(baseName)"
            } else {
                targetName = baseName
            }
            let dest = workingDir.appendingPathComponent(targetName)
            do {
                try FileManager.default.copyItem(at: safeSrc, to: dest)
                copiedNames.append(targetName)
            } catch {
                print("⚠️ Failed to copy \(safeSrc.path) to working dir: \(error)")
            }
        }

        guard !copiedNames.isEmpty else {
            try? FileManager.default.removeItem(at: workingDir)
            return nil
        }

        let archiveName: String
        if urls.count == 1, let singleName = copiedNames.first {
            archiveName = "\(singleName).zip"
        } else {
            archiveName = suggestedName ?? "Archive.zip"
        }
        let archiveURL = workingDir.appendingPathComponent(archiveName)
        let args = ["-r", "-q", archiveURL.path] + copiedNames
        let ok = runZip(arguments: args, currentDirectory: workingDir)
        if ok {
            // Remove the copied (uncompressed) items so the temp folder contains only the archive
            do {
                let contents = try FileManager.default.contentsOfDirectory(at: workingDir, includingPropertiesForKeys: nil)
                for file in contents {
                    if file.standardizedFileURL != archiveURL.standardizedFileURL {
                        try FileManager.default.removeItem(at: file)
                    }
                }
            } catch {
                print("⚠️ Failed to cleanup working directory after zip: \(error)")
            }
            return archiveURL
        } else {
            try? FileManager.default.removeItem(at: workingDir)
            return nil
        }
    }
    
    // MARK: - Content Creation Helpers
    
    
    private func createWeblocContent(for url: URL) -> String {
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>URL</key>
            <string>\(url.absoluteString)</string>
        </dict>
        </plist>
        """
    }
}

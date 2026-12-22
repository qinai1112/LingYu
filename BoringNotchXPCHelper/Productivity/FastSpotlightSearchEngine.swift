import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 4. Fast Global File Search Engine (Spotlight mdfind, Zero Background Index)

enum FastSpotlightSearchEngine {
    private static let excludedPathFragments: [String] = [
        "/Library/Caches/",
        "/Library/Application Support/",
        "/Library/Containers/",
        "/Library/Group Containers/",
        "/Library/Logs/",
        "/.Trash/",
        "/node_modules/",
        "/.git/",
        "/DerivedData/",
        "/.build/",
        "/__pycache__/"
    ]

    static func search(query rawQuery: String, category: String, limit: Int) -> String? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return "[]" }

        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\"", with: "\\\"")

        var expr = "kMDItemFSName == '*\(escaped)*'cdw"
        switch category.lowercased() {
        case "doc":
            expr += " && (kMDItemContentTypeTree == 'public.content' || kMDItemContentTypeTree == 'com.adobe.pdf' || kMDItemContentTypeTree == 'org.openxmlformats.wordprocessingml.document' || kMDItemContentTypeTree == 'public.text')"
        case "image":
            expr += " && kMDItemContentTypeTree == 'public.image'"
        case "video":
            expr += " && (kMDItemContentTypeTree == 'public.movie' || kMDItemContentTypeTree == 'public.video')"
        case "archive":
            expr += " && kMDItemContentTypeTree == 'public.archive'"
        default:
            break
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        proc.arguments = [expr]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return "[]"
        }

        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let text = String(decoding: outData, as: UTF8.self)
        let home = NSHomeDirectory()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)

        struct Candidate {
            let path: String
            let name: String
            let directory: String
            let sizeBytes: Int64
            let modifiedEpoch: Double
            let ext: String
            let isDirectory: Bool
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(lines.count, 160))

        for rawLine in lines {
            let path = String(rawLine)
            // Keep user files (Home & external /Volumes) and skip noisy system/build paths
            let inUserScope = path.hasPrefix(home) || path.hasPrefix("/Volumes/")
            guard inUserScope else { continue }
            if path.hasPrefix("/System/") || path.hasPrefix("/Applications/") || path.hasPrefix("/usr/") { continue }
            if excludedPathFragments.contains(where: { path.contains($0) }) { continue }

            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }

            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]) else {
                continue
            }
            let isDir = values.isDirectory ?? false
            // Filter out .app bundles unless explicitly searched
            if isDir && url.pathExtension.lowercased() == "app" { continue }

            let modEpoch = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            let sizeBytes = Int64(values.fileSize ?? 0)
            let dirDisplay = url.deletingLastPathComponent().path.replacingOccurrences(of: home, with: "~")

            candidates.append(Candidate(
                path: path,
                name: name,
                directory: dirDisplay,
                sizeBytes: sizeBytes,
                modifiedEpoch: modEpoch,
                ext: url.pathExtension.lowercased(),
                isDirectory: isDir
            ))
            if candidates.count >= 240 { break }
        }

        // Prioritize exact prefix matches + most recently modified files
        let lowerQuery = query.lowercased()
        candidates.sort { a, b in
            let aPrefix = a.name.lowercased().hasPrefix(lowerQuery)
            let bPrefix = b.name.lowercased().hasPrefix(lowerQuery)
            if aPrefix != bPrefix { return aPrefix }
            return a.modifiedEpoch > b.modifiedEpoch
        }

        let capped = candidates.prefix(max(1, min(60, limit)))
        let jsonArray: [[String: Any]] = capped.map { item in
            [
                "path": item.path,
                "name": item.name,
                "directory": item.directory,
                "sizeBytes": item.sizeBytes,
                "modifiedEpoch": item.modifiedEpoch,
                "ext": item.ext,
                "isDirectory": item.isDirectory
            ]
        }

        guard let data = try? JSONSerialization.data(withJSONObject: jsonArray) else { return "[]" }
        return String(data: data, encoding: .utf8)
    }
}

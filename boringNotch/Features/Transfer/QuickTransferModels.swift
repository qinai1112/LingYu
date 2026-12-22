import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct QuickTransferPeer: Identifiable, Codable, Equatable {
    let peerId: String
    let deviceName: String
    let platform: String
    let ip: String
    let port: Int
    let lastSeen: Double

    var id: String { peerId }
    var baseURL: String { "http://\(ip):\(port)" }
    var platformBadge: String {
        platform.lowercased() == "windows" ? "Win" : "Mac"
    }
}

struct QuickTransferItem: Identifiable, Codable, Equatable {
    let id: String
    /// "receivedFile" | "sharedFile" | "receivedText" | "sentText"
    let kind: String
    let title: String
    let filePath: String?
    let fileSize: Int64
    let text: String?
    let senderName: String?
    let senderPlatform: String?
    let timestamp: Double

    var isFile: Bool {
        kind == "receivedFile" || kind == "sharedFile"
    }

    var isFromPhone: Bool {
        kind == "receivedFile" || kind == "receivedText"
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var detectedURL: URL? {
        guard let text else { return nil }
        let pattern = #"https?://[^\s]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        return URL(string: String(text[range]))
    }

    var formattedTime: String {
        let date = Date(timeIntervalSince1970: timestamp)
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}

struct QuickTransferProgress: Codable, Equatable {
    let id: String
    /// "upload" (Phone -> Mac) | "download" (Mac -> Phone)
    let direction: String
    let fileName: String
    let transferredBytes: Int64
    let totalBytes: Int64
    let progress: Double
    let updatedAt: Double

    var isPhoneToMac: Bool {
        direction == "upload"
    }

    var percentageText: String {
        "\(Int(round(min(1.0, max(0.0, progress)) * 100)))%"
    }

    var sizeSummary: String {
        let cur = ByteCountFormatter.string(fromByteCount: transferredBytes, countStyle: .file)
        let tot = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(cur) / \(tot)"
    }
}

struct LanTransferSnapshotPayload: Codable {
    let running: Bool
    let url: String
    let ip: String
    let port: Int
    let saveDir: String
    let revision: Int
    let activeTransfer: QuickTransferProgress?
    let items: [QuickTransferItem]
    let peers: [QuickTransferPeer]?
}

enum PendingTransferPayload: Equatable {
    case files([URL])
    case text(String)

    var headerPrompt: String {
        switch self {
        case .files(let urls):
            return urls.count == 1 ? "发送文件给谁？" : "发送 \(urls.count) 项给谁？"
        case .text:
            return "发送文字给谁？"
        }
    }

    var summaryTitle: String {
        switch self {
        case .files(let urls):
            guard let first = urls.first else { return "" }
            return urls.count == 1 ? first.lastPathComponent : "\(first.lastPathComponent) 等 \(urls.count) 项"
        case .text(let str):
            let flat = str.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return flat.count > 26 ? String(flat.prefix(26)) + "…" : flat
        }
    }
}

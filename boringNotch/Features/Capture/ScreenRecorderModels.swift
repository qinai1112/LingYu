import AppKit
import Foundation

// MARK: - Models

enum RecordingTargetMode: String, CaseIterable, Identifiable {
    case fullScreen
    case window
    case region

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fullScreen: return "全屏"
        case .window: return "窗口"
        case .region: return "区域"
        }
    }

    var icon: String {
        switch self {
        case .fullScreen: return "display"
        case .window: return "macwindow"
        case .region: return "dashed"
        }
    }
}

enum ScreenRecordingPhase: Equatable {
    case idle
    case selectingTarget
    case countdown(Int)
    case recording
    case paused
    case finalizing
}

struct RecordingItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let fileName: String
    let createdAt: Date
    let duration: Double
    let fileSize: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let isExported: Bool

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }

    var fileExtensionUpper: String {
        url.pathExtension.uppercased()
    }

    var formattedDuration: String {
        ScreenRecorderManager.formatDuration(duration)
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var resolutionLabel: String {
        guard pixelWidth > 0 && pixelHeight > 0 else { return "" }
        return "\(pixelWidth)×\(pixelHeight)"
    }
}

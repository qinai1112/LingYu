import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 4. Home Frameless Quick App Launcher (Nook X 2x3 Vibrant App Icons)

struct HomeAppLauncherCatalog {
    /// Static rasterized icon cache keyed by symlink-resolved app path so hovering never re-queries
    /// NSWorkspace.shared.icon(forFile:) (fixes macOS 26 Tahoe hover flicker & removes Safari alias arrows).
    @MainActor private static var iconCache: [String: NSImage] = [:]

    @MainActor
    static func cachedIcon(for rawPath: String) -> NSImage {
        let resolvedPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
        if let cached = iconCache[resolvedPath] {
            return cached
        }
        let rawIcon = NSWorkspace.shared.icon(forFile: resolvedPath)
        // Rasterize once into a crisp 96x96 bitmap so SwiftUI hover animations never re-composite dynamic AppKit icons
        let targetSize = NSSize(width: 96, height: 96)
        let baked = NSImage(size: targetSize)
        baked.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        rawIcon.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        baked.unlockFocus()
        baked.isTemplate = false
        iconCache[resolvedPath] = baked
        return baked
    }

    static func resolvedAppPaths(from saved: [String]) -> [String] {
        let fm = FileManager.default
        let validSaved = saved.filter { fm.fileExists(atPath: $0) }
        if !validSaved.isEmpty {
            return Array(validSaved.prefix(6))
        }
        let defaults = [
            "/Applications/Google Chrome.app",
            "/Applications/Safari.app",
            "/Applications/WeChat.app",
            "/Applications/NeteaseMusic.app",
            "/Applications/Antigravity.app",
            "/Applications/Cursor.app",
            "/Applications/Visual Studio Code.app",
            "/System/Applications/Utilities/Terminal.app",
            "/System/Library/CoreServices/Finder.app",
            "/System/Applications/Notes.app"
        ]
        var found: [String] = []
        for path in defaults where fm.fileExists(atPath: path) {
            found.append(path)
            if found.count >= 6 { break }
        }
        return found
    }

    @MainActor
    static func pickApplicationPath() -> String? {
        let panel = NSOpenPanel()
        panel.title = "选择添加到快捷启动的应用"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

struct HomeLauncherWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @Default(.homeLauncherAppPaths) private var savedPaths
    @Default(.notchExpandedSize) private var expandedSize
    @State private var hoveredPath: String? = nil

    private var gridSpacing: CGFloat {
        switch expandedSize {
        case .standard: return 8
        case .large: return 10
        case .extraLarge: return 12
        }
    }

    private var iconSize: CGFloat {
        switch expandedSize {
        case .standard: return 42
        case .large: return 50
        case .extraLarge: return 60
        }
    }

    private var columns: [GridItem] {
        [
            GridItem(.flexible(), spacing: gridSpacing),
            GridItem(.flexible(), spacing: gridSpacing),
            GridItem(.flexible(), spacing: gridSpacing)
        ]
    }

    var body: some View {
        let paths = HomeAppLauncherCatalog.resolvedAppPaths(from: savedPaths)
        // Frameless vibrant 2x3 app grid floating directly over smoked glass (rasterized icons = zero hover flicker!)
        LazyVGrid(columns: columns, spacing: gridSpacing) {
            ForEach(paths, id: \.self) { path in
                let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                let appName = FileManager.default.displayName(atPath: resolvedURL.path).replacingOccurrences(of: ".app", with: "")
                let icon = HomeAppLauncherCatalog.cachedIcon(for: path)
                let isHovered = hoveredPath == path

                Button {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    NSWorkspace.shared.openApplication(at: resolvedURL, configuration: config)
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                        vm.close()
                    }
                } label: {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: iconSize, height: iconSize)
                        .shadow(color: .black.opacity(isHovered ? 0.50 : 0.28), radius: isHovered ? 6 : 3, y: 2)
                        .scaleEffect(isHovered ? 1.08 : 1.0)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        hoveredPath = hovering ? path : (hoveredPath == path ? nil : hoveredPath)
                    }
                }
                .help("启动 \(appName)（右键可替换应用）")
                .contextMenu {
                    Button("替换此位置的应用…") {
                        if let newPath = HomeAppLauncherCatalog.pickApplicationPath() {
                            var current = HomeAppLauncherCatalog.resolvedAppPaths(from: savedPaths)
                            if let idx = current.firstIndex(of: path) {
                                current[idx] = newPath
                                savedPaths = current
                            }
                        }
                    }
                    Button("恢复默认应用列表") {
                        savedPaths = []
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

//
//  FullscreenMediaDetection.swift
//  boringNotch
//
//  Created by Richard Kunkli on 06/09/2024.
//

import Foundation
import Combine
import Defaults
import MacroVisionKit

@MainActor
final class FullscreenMediaDetector: ObservableObject {
    static let shared = FullscreenMediaDetector()
    
    @Published var fullscreenStatus: [String: Bool] = [:]
    
    private var monitorTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var latestSpaces: [MacroVisionKit.FullScreenMonitor.SpaceInfo] = []
    
    private init() {
        startMonitoring()
        Defaults.publisher(.hideNotchOption)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStatus(with: self.latestSpaces)
            }
            .store(in: &cancellables)
        MusicManager.shared.$bundleIdentifier
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStatus(with: self.latestSpaces)
            }
            .store(in: &cancellables)
    }
    
    deinit {
        monitorTask?.cancel()
    }
    
    private func startMonitoring() {
        monitorTask = Task { @MainActor in
            let stream = await FullScreenMonitor.shared.spaceChanges()
            for await spaces in stream {
                latestSpaces = spaces
                updateStatus(with: spaces)
            }
        }
    }
    
    private func updateStatus(with spaces: [MacroVisionKit.FullScreenMonitor.SpaceInfo]) {
        var newStatus: [String: Bool] = [:]
        let option = Defaults[.hideNotchOption]
        
        for space in spaces {
            if let uuid = space.screenUUID {
                let shouldDetect: Bool
                switch option {
                case .nowPlayingOnly:
                    if let musicSourceBundle = MusicManager.shared.bundleIdentifier, !musicSourceBundle.isEmpty {
                        shouldDetect = space.runningApps.contains(musicSourceBundle)
                    } else {
                        shouldDetect = false
                    }
                case .always:
                    shouldDetect = true
                case .never:
                    shouldDetect = false
                }
                newStatus[uuid] = shouldDetect
            }
        }
        
        self.fullscreenStatus = newStatus
    }
}

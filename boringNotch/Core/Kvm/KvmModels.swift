import Foundation

// MARK: - Models

struct KvmDiscoveredPeer: Identifiable, Equatable, Codable {
    var id: String { peerId }
    let peerId: String
    var deviceName: String
    var platform: String
    var ip: String
    var tcpPort: Int
    var udpPort: Int
    var lockScreenCapable: Bool
    var lastSeen: Double
}

struct KvmTrustedPeer: Codable, Equatable, Identifiable {
    var id: String { peerId }
    let peerId: String
    var deviceName: String
    var platform: String
    var lastIP: String
    var tcpPort: Int
    var udpPort: Int
    var secret: String
}

struct KvmPendingPairPrompt: Identifiable, Equatable {
    let id = UUID()
    let peerId: String
    let deviceName: String
    let platform: String
    let pin: String
    let secret: String
}

enum KvmControlPhase: Equatable {
    case idle
    case waitingBoot(peerName: String)       // Switched display; silently reconnecting while remote PC boots
    case controlling(peerId: String, peerName: String)
    case controlledBy(peerId: String, peerName: String)
}

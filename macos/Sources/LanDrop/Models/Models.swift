import Foundation

enum DeviceType: String, Codable, CaseIterable {
    case macos
    case android
    case unknown

    var symbolName: String {
        switch self {
        case .macos: return "laptopcomputer"
        case .android: return "smartphone"
        case .unknown: return "desktopcomputer"
        }
    }

    var displayLabel: String {
        switch self {
        case .macos: return "Mac"
        case .android: return "Android"
        case .unknown: return "设备"
        }
    }
}

enum DiscoverySource: String, Codable {
    case mdns
    case manualIP
    case qrCode
    case incoming
}

struct TrustedDevice: Identifiable, Codable, Equatable {
    let id: String // deviceId
    var originalName: String
    var customAlias: String?
    var deviceType: DeviceType
    var fingerprint: String // 64-hex SHA-256 of X.509 DER
    var lastHost: String?
    var lastPort: Int
    var autoReceive: Bool
    var notifyOnOnline: Bool
    var addedAt: Date
    var lastSeenAt: Date

    var displayName: String {
        if let alias = customAlias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            return alias
        }
        return originalName
    }

    var shortFingerprint: String {
        let prefix = String(fingerprint.prefix(8)).uppercased()
        if prefix.count == 8 {
            return "\(prefix.prefix(4))-\(prefix.suffix(4))"
        }
        return prefix
    }
}

struct ManualEndpoint: Identifiable, Codable, Equatable {
    var id: String { "\(host):\(port)" }
    var host: String
    var port: Int
    var label: String?
    var lastKnownDeviceId: String?
    var lastKnownName: String?
    var addedAt: Date
}

struct DiscoveredPeer: Identifiable, Equatable {
    let id: String // deviceId (or host:port before probed)
    var deviceId: String
    var deviceName: String
    var deviceType: DeviceType
    var host: String
    var port: Int
    var fingerprint: String?
    var source: DiscoverySource
    var isOnline: Bool
    var acceptingTransfers: Bool
    var clipboardEnabled: Bool
    var lastSeen: Date
    var viaRelay: Bool = false
}

enum TransferDirection: String, Codable {
    case send
    case receive
}

enum TransferKind: String, Codable {
    case files
    case text
}

enum TransferStatus: String, Codable {
    case preparing
    case waitingApproval
    case inProgress
    case paused
    case completed
    case failed
    case cancelled
    case declined
}

struct TransferFileSnapshot: Codable, Equatable, Identifiable {
    var id: String { itemId }
    let itemId: String
    let fileName: String
    let relativePath: String
    let size: Int64
    var transferredBytes: Int64
    var sha256: String?
    var localPath: String?
    var savedPath: String?
}

struct TransferRecord: Identifiable, Codable, Equatable {
    let id: String // transferId
    var direction: TransferDirection
    var kind: TransferKind
    var peerDeviceId: String
    var peerName: String
    var peerHost: String
    var peerPort: Int
    var peerFingerprint: String?
    var items: [TransferFileSnapshot]
    var textPreview: String?
    var totalBytes: Int64
    var transferredBytes: Int64
    var status: TransferStatus
    var errorMessage: String?
    var startedAt: Date
    var finishedAt: Date?
    var speedBytesPerSec: Double

    var progress: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
    }

    var summaryTitle: String {
        if kind == .text {
            return textPreview ?? "文本内容"
        }
        if items.count == 1, let first = items.first {
            return first.fileName
        }
        return "\(items.first?.fileName ?? "文件") 等 \(items.count) 项"
    }
}

struct AppSettings: Codable, Equatable {
    var deviceName: String = Host.current().localizedName ?? "My Mac"
    var listenPort: Int = 53317
    var saveDirectoryPath: String = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? NSHomeDirectory() + "/Downloads"
    var autoReceiveFromWhitelist: Bool = true
    var clipboardSyncEnabled: Bool = true
    var autoCopyReceivedText: Bool = true
    var silentNotifications: Bool = true
    var pauseOnLidClose: Bool = true
    var keepRunningWithExternalDisplay: Bool = false
    var launchAtLogin: Bool = false
    var notifyOnDeviceOnline: Bool = false
    var autoResumeOnWake: Bool = true
    var bypassTunForLan: Bool = true
    var relayServerEnabled: Bool = false
    var relayServerPort: Int = 53319
    var relayServerToken: String = ""
    var relayClientEnabled: Bool = false
    var relayClientHost: String = ""
    var relayClientPort: Int = 53319
    var relayClientToken: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = AppSettings()
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? def.deviceName
        listenPort = try c.decodeIfPresent(Int.self, forKey: .listenPort) ?? def.listenPort
        saveDirectoryPath = try c.decodeIfPresent(String.self, forKey: .saveDirectoryPath) ?? def.saveDirectoryPath
        autoReceiveFromWhitelist = try c.decodeIfPresent(Bool.self, forKey: .autoReceiveFromWhitelist) ?? def.autoReceiveFromWhitelist
        clipboardSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardSyncEnabled) ?? def.clipboardSyncEnabled
        autoCopyReceivedText = try c.decodeIfPresent(Bool.self, forKey: .autoCopyReceivedText) ?? def.autoCopyReceivedText
        silentNotifications = try c.decodeIfPresent(Bool.self, forKey: .silentNotifications) ?? def.silentNotifications
        pauseOnLidClose = try c.decodeIfPresent(Bool.self, forKey: .pauseOnLidClose) ?? def.pauseOnLidClose
        keepRunningWithExternalDisplay = try c.decodeIfPresent(Bool.self, forKey: .keepRunningWithExternalDisplay) ?? def.keepRunningWithExternalDisplay
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? def.launchAtLogin
        notifyOnDeviceOnline = try c.decodeIfPresent(Bool.self, forKey: .notifyOnDeviceOnline) ?? def.notifyOnDeviceOnline
        autoResumeOnWake = try c.decodeIfPresent(Bool.self, forKey: .autoResumeOnWake) ?? def.autoResumeOnWake
        bypassTunForLan = try c.decodeIfPresent(Bool.self, forKey: .bypassTunForLan) ?? def.bypassTunForLan
        relayServerEnabled = try c.decodeIfPresent(Bool.self, forKey: .relayServerEnabled) ?? def.relayServerEnabled
        relayServerPort = try c.decodeIfPresent(Int.self, forKey: .relayServerPort) ?? def.relayServerPort
        relayServerToken = try c.decodeIfPresent(String.self, forKey: .relayServerToken) ?? def.relayServerToken
        relayClientEnabled = try c.decodeIfPresent(Bool.self, forKey: .relayClientEnabled) ?? def.relayClientEnabled
        relayClientHost = try c.decodeIfPresent(String.self, forKey: .relayClientHost) ?? def.relayClientHost
        relayClientPort = try c.decodeIfPresent(Int.self, forKey: .relayClientPort) ?? def.relayClientPort
        relayClientToken = try c.decodeIfPresent(String.self, forKey: .relayClientToken) ?? def.relayClientToken
    }
}

struct PendingApprovalRequest: Identifiable {
    let id: String
    let peerDeviceId: String
    let peerName: String
    let peerType: DeviceType
    let peerFingerprint: String
    let peerHost: String
    let peerPort: Int
    let kind: TransferKind // .files or .text, or pair request
    let isPairOnly: Bool
    let fileSummary: String
    let totalBytes: Int64
    let fileCount: Int
    let textPreview: String?
    let respond: (ApprovalChoice) -> Void
}

enum ApprovalChoice {
    case acceptAndWhitelist
    case acceptOnce
    case decline
}

// MARK: - Wire Protocol JSON Models (v1)

struct ProtocolEnvelope: Codable {
    let type: String
}

struct HelloMessage: Codable {
    var type: String = "HELLO"
    let protocolVersion: Int
    let deviceId: String
    let deviceName: String
    let deviceType: String
    let listenPort: Int
    let certDerBase64: String
    let timestamp: Int64
    let signatureBase64: String
    var viaRelay: Bool? = nil
    var claimedHost: String? = nil
}

struct HelloAckMessage: Codable {
    var type: String = "HELLO_ACK"
    let accepted: Bool
    let deviceId: String
    let deviceName: String
    let deviceType: String
    let fingerprint: String
    let isTrusted: Bool
    let acceptingTransfers: Bool
    let clipboardEnabled: Bool
    let error: String?
}

struct PingMessage: Codable {
    var type: String = "PING"
}

struct PongMessage: Codable {
    var type: String = "PONG"
    let deviceId: String
    let deviceName: String
    let deviceType: String
    let fingerprint: String
    let isTrusted: Bool
    let acceptingTransfers: Bool
    let clipboardEnabled: Bool
}

struct PairRequestMessage: Codable {
    var type: String = "PAIR_REQUEST"
    let deviceName: String
    let listenPort: Int
}

struct PairResponseMessage: Codable {
    var type: String = "PAIR_RESPONSE"
    let accepted: Bool
    let trusted: Bool
    let reason: String?
}

struct TransferOfferItem: Codable {
    let itemId: String
    let fileName: String
    let relativePath: String
    let size: Int64
    let sha256: String
    let mimeType: String
}

struct TransferOfferMessage: Codable {
    var type: String = "TRANSFER_OFFER"
    let transferId: String
    let totalBytes: Int64
    let items: [TransferOfferItem]
}

struct TransferDecisionMessage: Codable {
    var type: String = "TRANSFER_DECISION"
    let transferId: String
    let accepted: Bool
    let addedToWhitelist: Bool
    let resumeOffsets: [String: Int64]
    let reason: String?
}

struct ItemStartMessage: Codable {
    var type: String = "ITEM_START"
    let transferId: String
    let itemId: String
    let offset: Int64
}

struct ItemEndMessage: Codable {
    var type: String = "ITEM_END"
    let transferId: String
    let itemId: String
    let sha256: String
}

struct ItemAckMessage: Codable {
    var type: String = "ITEM_ACK"
    let transferId: String
    let itemId: String
    let ok: Bool
    let savedName: String?
    let error: String?
}

struct TransferCompleteMessage: Codable {
    var type: String = "TRANSFER_COMPLETE"
    let transferId: String
}

struct TransferPauseMessage: Codable {
    var type: String = "TRANSFER_PAUSE"
    let transferId: String
    let reason: String
}

struct TransferCancelMessage: Codable {
    var type: String = "TRANSFER_CANCEL"
    let transferId: String
}

struct TextPushMessage: Codable {
    var type: String = "TEXT_PUSH"
    let transferId: String
    let text: String
    let copyToClipboard: Bool
}

struct TextAckMessage: Codable {
    var type: String = "TEXT_ACK"
    let transferId: String
    let accepted: Bool
    let copied: Bool
    let reason: String?
}

struct QrPairingPayload: Codable {
    let v: Int
    let id: String
    let name: String
    let type: String
    let ips: [String]
    let port: Int
    let fp: String
}

struct QrRelayPayload: Codable {
    let v: Int
    let kind: String
    let name: String
    let ips: [String]
    let port: Int
    let token: String
}

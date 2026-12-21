import Foundation

@MainActor
final class PersistenceStore: ObservableObject {
    static let shared = PersistenceStore()

    @Published var settings: AppSettings {
        didSet { save(settings, to: settingsURL) }
    }
    @Published var trustedDevices: [TrustedDevice] {
        didSet { save(trustedDevices, to: trustedURL) }
    }
    @Published var manualEndpoints: [ManualEndpoint] {
        didSet { save(manualEndpoints, to: manualURL) }
    }
    @Published var transferHistory: [TransferRecord] {
        didSet { save(transferHistory, to: historyURL) }
    }

    private let baseDir: URL
    private let settingsURL: URL
    private let trustedURL: URL
    private let manualURL: URL
    private let historyURL: URL
    let partialDir: URL

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.baseDir = appSupport.appendingPathComponent("LanDrop", isDirectory: true)
        self.partialDir = baseDir.appendingPathComponent("partials", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: partialDir, withIntermediateDirectories: true)

        self.settingsURL = baseDir.appendingPathComponent("settings.json")
        self.trustedURL = baseDir.appendingPathComponent("trusted_devices.json")
        self.manualURL = baseDir.appendingPathComponent("manual_endpoints.json")
        self.historyURL = baseDir.appendingPathComponent("transfer_history.json")

        self.settings = Self.load(AppSettings.self, from: settingsURL, decoder: decoder) ?? AppSettings()
        self.trustedDevices = Self.load([TrustedDevice].self, from: trustedURL, decoder: decoder) ?? []
        self.manualEndpoints = Self.load([ManualEndpoint].self, from: manualURL, decoder: decoder) ?? []
        self.transferHistory = Self.load([TransferRecord].self, from: historyURL, decoder: decoder) ?? []
    }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL, decoder: JSONDecoder) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to url: URL) {
        if let data = try? encoder.encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Whitelist Helpers

    func trustedDevice(for deviceId: String) -> TrustedDevice? {
        trustedDevices.first { $0.id == deviceId }
    }

    func trustedDevice(byFingerprint fp: String) -> TrustedDevice? {
        trustedDevices.first { $0.fingerprint.lowercased() == fp.lowercased() }
    }

    func isTrusted(deviceId: String, fingerprint: String) -> Bool {
        guard let dev = trustedDevice(for: deviceId) else { return false }
        return dev.fingerprint.lowercased() == fingerprint.lowercased()
    }

    func upsertTrustedDevice(
        deviceId: String,
        name: String,
        type: DeviceType,
        fingerprint: String,
        host: String?,
        port: Int
    ) {
        let now = Date()
        if let idx = trustedDevices.firstIndex(where: { $0.id == deviceId }) {
            trustedDevices[idx].originalName = name
            trustedDevices[idx].deviceType = type
            trustedDevices[idx].fingerprint = fingerprint.lowercased()
            if let host = host, !host.isEmpty { trustedDevices[idx].lastHost = host }
            if port > 0 { trustedDevices[idx].lastPort = port }
            trustedDevices[idx].lastSeenAt = now
        } else {
            let device = TrustedDevice(
                id: deviceId,
                originalName: name,
                customAlias: nil,
                deviceType: type,
                fingerprint: fingerprint.lowercased(),
                lastHost: host,
                lastPort: port > 0 ? port : 53317,
                autoReceive: true,
                notifyOnOnline: false,
                addedAt: now,
                lastSeenAt: now
            )
            trustedDevices.insert(device, at: 0)
        }
    }

    func removeTrustedDevice(id: String) {
        trustedDevices.removeAll { $0.id == id }
    }

    func updateTrustedDevice(_ device: TrustedDevice) {
        if let idx = trustedDevices.firstIndex(where: { $0.id == device.id }) {
            trustedDevices[idx] = device
        }
    }

    // MARK: - Manual Endpoint Helpers

    func addManualEndpoint(host: String, port: Int, label: String? = nil, deviceId: String? = nil, deviceName: String? = nil) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, port > 0, port <= 65535 else { return }
        if let idx = manualEndpoints.firstIndex(where: { $0.host == trimmed && $0.port == port }) {
            if let label = label { manualEndpoints[idx].label = label }
            if let deviceId = deviceId { manualEndpoints[idx].lastKnownDeviceId = deviceId }
            if let deviceName = deviceName { manualEndpoints[idx].lastKnownName = deviceName }
        } else {
            manualEndpoints.insert(
                ManualEndpoint(
                    host: trimmed,
                    port: port,
                    label: label,
                    lastKnownDeviceId: deviceId,
                    lastKnownName: deviceName,
                    addedAt: Date()
                ),
                at: 0
            )
        }
    }

    func removeManualEndpoint(id: String) {
        manualEndpoints.removeAll { $0.id == id }
    }

    // MARK: - Transfer History

    func upsertTransfer(_ record: TransferRecord) {
        if let idx = transferHistory.firstIndex(where: { $0.id == record.id }) {
            transferHistory[idx] = record
        } else {
            transferHistory.insert(record, at: 0)
            if transferHistory.count > 200 {
                transferHistory = Array(transferHistory.prefix(200))
            }
        }
    }

    func clearCompletedHistory() {
        transferHistory.removeAll { $0.status == .completed || $0.status == .cancelled || $0.status == .declined }
    }

    func partialFileURL(transferId: String, itemId: String) -> URL {
        let safeTid = transferId.replacingOccurrences(of: "/", with: "_")
        let safeItem = itemId.replacingOccurrences(of: "/", with: "_")
        return partialDir.appendingPathComponent("\(safeTid)__\(safeItem).part")
    }
}

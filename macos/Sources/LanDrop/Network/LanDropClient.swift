import Foundation
import Network
import UniformTypeIdentifiers

struct PreparedFileItem {
    let itemId: String
    let fileURL: URL
    let fileName: String
    let relativePath: String
    let size: Int64
    let sha256: String
    let mimeType: String
}

final class LanDropClient {
    private let queue = DispatchQueue(label: "com.landrop.client", qos: .userInitiated)
    private let chunkSize = 256 * 1024

    struct ConnectedPeerSession {
        let framed: FramedConnection
        let helloAck: HelloAckMessage
        let serverFingerprint: String
        let viaRelay: Bool
        private let cleanupRelay: (() -> Void)?

        init(
            framed: FramedConnection,
            helloAck: HelloAckMessage,
            serverFingerprint: String,
            viaRelay: Bool = false,
            cleanupRelay: (() -> Void)? = nil
        ) {
            self.framed = framed
            self.helloAck = helloAck
            self.serverFingerprint = serverFingerprint
            self.viaRelay = viaRelay
            self.cleanupRelay = cleanupRelay
        }

        func close() {
            framed.close()
            cleanupRelay?()
        }
    }

    func connectAndHello(
        host: String,
        port: Int,
        expectedFingerprint: String?,
        timeoutSeconds: Double = 4.0
    ) async throws -> ConnectedPeerSession {
        let settings = await MainActor.run { PersistenceStore.shared.settings }
        let relayHost = settings.relayClientHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let relayEligible = settings.relayClientEnabled &&
            !relayHost.isEmpty &&
            settings.relayClientPort >= 1024 &&
            settings.relayClientPort <= 65535 &&
            relayHost != host &&
            NetworkInfo.isPrivateLanIPv4(host)

        let directTimeout = relayEligible ? min(timeoutSeconds, 2.0) : timeoutSeconds
        do {
            return try await openTLSAndHello(
                connectHost: host,
                connectPort: port,
                expectedFingerprint: expectedFingerprint,
                bypassTun: settings.bypassTunForLan && NetworkInfo.isPrivateLanIPv4(host),
                timeoutSeconds: directTimeout,
                viaRelay: false,
                cleanupRelay: nil
            )
        } catch let directErr {
            guard relayEligible else { throw directErr }
            let bridge = try await LanDropRelayClient.openTunnelBridge(
                relayHost: relayHost,
                relayPort: settings.relayClientPort,
                relayToken: settings.relayClientToken,
                targetHost: host,
                targetPort: port,
                bypassTun: settings.bypassTunForLan,
                timeoutSeconds: max(3.0, timeoutSeconds)
            )
            do {
                return try await openTLSAndHello(
                    connectHost: "127.0.0.1",
                    connectPort: Int(bridge.localPort),
                    expectedFingerprint: expectedFingerprint,
                    bypassTun: false,
                    timeoutSeconds: max(4.0, timeoutSeconds),
                    viaRelay: true,
                    cleanupRelay: bridge.closeBridge
                )
            } catch {
                bridge.closeBridge()
                throw error
            }
        }
    }

    private func openTLSAndHello(
        connectHost: String,
        connectPort: Int,
        expectedFingerprint: String?,
        bypassTun: Bool,
        timeoutSeconds: Double,
        viaRelay: Bool,
        cleanupRelay: (() -> Void)?
    ) async throws -> ConnectedPeerSession {
        let fpBox = ThreadSafeBox<String?>(nil)
        let tlsOptions = IdentityManager.shared.makeClientTLSOptions(
            expectedFingerprint: expectedFingerprint,
            onServerFingerprint: { fp in fpBox.set(fp) }
        )
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(2, Int(ceil(timeoutSeconds)))
        tcpOptions.noDelay = true
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)

        if bypassTun,
           let phys = PhysicalInterfaceTracker.shared.preferredPhysicalInterface(for: connectHost) {
            // Bind directly to physical Ethernet/Wi-Fi NIC so LAN traffic bypasses VPN/TUN split routes
            params.requiredInterface = phys
        }

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(connectPort)) else {
            throw LanDropError.connectionFailed("无效端口 \(connectPort)")
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(connectHost), port: nwPort)
        let connection = NWConnection(to: endpoint, using: params)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let done = ThreadSafeBox(false)
            let finish: (Result<Void, Error>) -> Void = { result in
                if done.getAndSet(true) { return }
                switch result {
                case .success: cont.resume(returning: ())
                case .failure(let err):
                    connection.cancel()
                    cont.resume(throwing: err)
                }
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let err):
                    finish(.failure(LanDropError.connectionFailed(err.localizedDescription)))
                case .waiting(let err):
                    finish(.failure(LanDropError.connectionFailed(err.localizedDescription)))
                case .cancelled:
                    finish(.failure(LanDropError.cancelled))
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(LanDropError.connectionFailed("连接超时")))
            }
        }

        let framed = FramedConnection(connection: connection)
        guard let serverFp = fpBox.get(), !serverFp.isEmpty else {
            framed.close()
            cleanupRelay?()
            throw LanDropError.authenticationFailed("未能获取对方证书指纹")
        }

        let (deviceName, listenPort) = await MainActor.run {
            (PersistenceStore.shared.settings.deviceName, PersistenceStore.shared.settings.listenPort)
        }
        let now = Int64(Date().timeIntervalSince1970)
        guard let sig = IdentityManager.shared.signHello(serverFingerprint: serverFp, timestamp: now) else {
            framed.close()
            cleanupRelay?()
            throw LanDropError.authenticationFailed("本地签名失败")
        }

        let localPrimaryIp = viaRelay ? NetworkInfo.localIPv4Interfaces().first?.ip : nil
        let hello = HelloMessage(
            protocolVersion: 1,
            deviceId: IdentityManager.shared.deviceId,
            deviceName: deviceName,
            deviceType: DeviceType.macos.rawValue,
            listenPort: listenPort,
            certDerBase64: IdentityManager.shared.certDer.base64EncodedString(),
            timestamp: now,
            signatureBase64: sig,
            viaRelay: viaRelay ? true : nil,
            claimedHost: localPrimaryIp
        )
        try await framed.sendJSON(hello)
        let ack = try await framed.readJSON(HelloAckMessage.self)
        guard ack.accepted else {
            framed.close()
            cleanupRelay?()
            throw LanDropError.authenticationFailed(ack.error ?? "对方拒绝握手")
        }
        return ConnectedPeerSession(
            framed: framed,
            helloAck: ack,
            serverFingerprint: serverFp,
            viaRelay: viaRelay,
            cleanupRelay: cleanupRelay
        )
    }

    func ping(host: String, port: Int, expectedFingerprint: String? = nil, timeoutSeconds: Double = 2.0) async throws -> (PongMessage, Bool) {
        let session = try await connectAndHello(
            host: host,
            port: port,
            expectedFingerprint: expectedFingerprint,
            timeoutSeconds: timeoutSeconds
        )
        defer { session.close() }
        try await session.framed.sendJSON(PingMessage())
        let pong = try await session.framed.readJSON(PongMessage.self)
        return (pong, session.viaRelay)
    }

    func pairRequest(host: String, port: Int, expectedFingerprint: String? = nil) async throws -> (HelloAckMessage, PairResponseMessage) {
        let session = try await connectAndHello(
            host: host,
            port: port,
            expectedFingerprint: expectedFingerprint,
            timeoutSeconds: 6.0
        )
        defer { session.close() }
        let (deviceName, listenPort) = await MainActor.run {
            (PersistenceStore.shared.settings.deviceName, PersistenceStore.shared.settings.listenPort)
        }
        try await session.framed.sendJSON(PairRequestMessage(deviceName: deviceName, listenPort: listenPort))
        let resp = try await session.framed.readJSON(PairResponseMessage.self)
        return (session.helloAck, resp)
    }

    func sendText(
        host: String,
        port: Int,
        expectedFingerprint: String?,
        transferId: String,
        text: String,
        copyToClipboard: Bool
    ) async throws -> (HelloAckMessage, TextAckMessage) {
        let session = try await connectAndHello(
            host: host,
            port: port,
            expectedFingerprint: expectedFingerprint,
            timeoutSeconds: 5.0
        )
        defer { session.close() }
        try await session.framed.sendJSON(TextPushMessage(
            transferId: transferId,
            text: text,
            copyToClipboard: copyToClipboard
        ))
        let ack = try await session.framed.readJSON(TextAckMessage.self)
        return (session.helloAck, ack)
    }

    func prepareItems(from urls: [URL]) throws -> [PreparedFileItem] {
        var result: [PreparedFileItem] = []
        let fm = FileManager.default
        var counter = 0

        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let rootName = url.lastPathComponent
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let fileURL as URL in enumerator {
                        let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard values?.isRegularFile == true else { continue }
                        let rel = fileURL.path.replacingOccurrences(of: url.path + "/", with: "")
                        let fullRel = "\(rootName)/\(rel)"
                        let size = Int64(values?.fileSize ?? 0)
                        let sha = try LanDropServer.sha256File(at: fileURL)
                        let mime = Self.mimeType(for: fileURL)
                        result.append(PreparedFileItem(
                            itemId: "\(counter)",
                            fileURL: fileURL,
                            fileName: fileURL.lastPathComponent,
                            relativePath: fullRel,
                            size: size,
                            sha256: sha,
                            mimeType: mime
                        ))
                        counter += 1
                    }
                }
            } else {
                let attrs = try fm.attributesOfItem(atPath: url.path)
                let size = (attrs[.size] as? Int64) ?? 0
                let sha = try LanDropServer.sha256File(at: url)
                let mime = Self.mimeType(for: url)
                result.append(PreparedFileItem(
                    itemId: "\(counter)",
                    fileURL: url,
                    fileName: url.lastPathComponent,
                    relativePath: url.lastPathComponent,
                    size: size,
                    sha256: sha,
                    mimeType: mime
                ))
                counter += 1
            }
        }
        return result
    }

    func sendPreparedItems(
        host: String,
        port: Int,
        expectedFingerprint: String?,
        transferId: String,
        items: [PreparedFileItem],
        shouldPause: @escaping () -> Bool,
        shouldCancel: @escaping () -> Bool,
        onConnected: @escaping (HelloAckMessage) -> Void,
        onProgress: @escaping (_ itemId: String, _ itemTransferred: Int64, _ totalTransferred: Int64, _ speed: Double) -> Void
    ) async throws {
        let session = try await connectAndHello(
            host: host,
            port: port,
            expectedFingerprint: expectedFingerprint,
            timeoutSeconds: 6.0
        )
        defer { session.close() }
        onConnected(session.helloAck)

        let totalBytes = items.reduce(Int64(0)) { $0 + $1.size }
        let offerItems = items.map {
            TransferOfferItem(
                itemId: $0.itemId,
                fileName: $0.fileName,
                relativePath: $0.relativePath,
                size: $0.size,
                sha256: $0.sha256,
                mimeType: $0.mimeType
            )
        }

        try await session.framed.sendJSON(TransferOfferMessage(
            transferId: transferId,
            totalBytes: totalBytes,
            items: offerItems
        ))

        let decision = try await session.framed.readJSON(TransferDecisionMessage.self)
        guard decision.accepted else {
            throw LanDropError.rejected(decision.reason ?? "对方拒绝接收")
        }

        if decision.addedToWhitelist {
            let ack = session.helloAck
            await MainActor.run {
                PersistenceStore.shared.upsertTrustedDevice(
                    deviceId: ack.deviceId,
                    name: ack.deviceName,
                    type: DeviceType(rawValue: ack.deviceType) ?? .unknown,
                    fingerprint: session.serverFingerprint,
                    host: host,
                    port: port
                )
            }
        }

        var itemProgress: [String: Int64] = [:]
        for item in items {
            itemProgress[item.itemId] = min(item.size, max(0, decision.resumeOffsets[item.itemId] ?? 0))
        }

        let startTime = Date()
        var sessionBytesSent: Int64 = 0
        var lastReport = Date.distantPast

        for item in items {
            if shouldCancel() {
                try? await session.framed.sendJSON(TransferCancelMessage(transferId: transferId))
                throw LanDropError.cancelled
            }
            if shouldPause() {
                try? await session.framed.sendJSON(TransferPauseMessage(transferId: transferId, reason: "LID_CLOSED"))
                throw LanDropError.pausedBySystem
            }

            let offset = itemProgress[item.itemId] ?? 0
            try await session.framed.sendJSON(ItemStartMessage(
                transferId: transferId,
                itemId: item.itemId,
                offset: offset
            ))

            if offset < item.size {
                let handle = try FileHandle(forReadingFrom: item.fileURL)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset))

                var sentForItem = offset
                while sentForItem < item.size {
                    if shouldCancel() {
                        try? await session.framed.sendJSON(TransferCancelMessage(transferId: transferId))
                        throw LanDropError.cancelled
                    }
                    if shouldPause() {
                        try? await session.framed.sendJSON(TransferPauseMessage(transferId: transferId, reason: "LID_CLOSED"))
                        throw LanDropError.pausedBySystem
                    }

                    let chunk = handle.readData(ofLength: chunkSize)
                    if chunk.isEmpty { break }
                    try await session.framed.sendDataChunk(chunk)
                    sentForItem += Int64(chunk.count)
                    sessionBytesSent += Int64(chunk.count)
                    itemProgress[item.itemId] = sentForItem

                    let now = Date()
                    if now.timeIntervalSince(lastReport) >= 0.12 || sentForItem >= item.size {
                        let totalSent = itemProgress.values.reduce(0, +)
                        let elapsed = max(0.05, now.timeIntervalSince(startTime))
                        onProgress(item.itemId, sentForItem, totalSent, Double(sessionBytesSent) / elapsed)
                        lastReport = now
                    }
                }
            }

            try await session.framed.sendJSON(ItemEndMessage(
                transferId: transferId,
                itemId: item.itemId,
                sha256: item.sha256
            ))

            let itemAck = try await session.framed.readJSON(ItemAckMessage.self)
            guard itemAck.ok else {
                throw LanDropError.rejected(itemAck.error ?? "文件接收确认失败")
            }
            itemProgress[item.itemId] = item.size
            let totalSent = itemProgress.values.reduce(0, +)
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            onProgress(item.itemId, item.size, totalSent, Double(sessionBytesSent) / elapsed)
        }

        try await session.framed.sendJSON(TransferCompleteMessage(transferId: transferId))
    }

    private static func mimeType(for url: URL) -> String {
        if let utType = UTType(filenameExtension: url.pathExtension),
           let mime = utType.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }
}

final class ThreadSafeBox<T> {
    private var value: T
    private let lock = NSLock()

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func getAndSet(_ newValue: T) -> T {
        lock.lock()
        defer { lock.unlock() }
        let old = value
        value = newValue
        return old
    }
}

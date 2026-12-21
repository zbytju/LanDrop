import Foundation
import Network
import CryptoKit
import AppKit

final class LanDropServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.landrop.server", qos: .userInitiated)
    private var activeConnections: [ObjectIdentifier: FramedConnection] = [:]
    private let lock = NSLock()

    var onServerStateChanged: ((Bool, String?) -> Void)?
    var onRequestApproval: ((PendingApprovalRequest) -> Void)?
    var onTransferUpdated: ((TransferRecord) -> Void)?
    var onTransferFinished: ((TransferRecord) -> Void)?
    var onTextReceived: ((TransferRecord, String, Bool) -> Void)?

    private(set) var isRunning = false
    private(set) var currentPort: Int = 53317

    func start(port: Int, deviceName: String) {
        stop()
        currentPort = port

        let tlsOptions = IdentityManager.shared.makeServerTLSOptions()
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.noDelay = true
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            onServerStateChanged?(false, "端口无效：\(port)")
            return
        }

        do {
            let listener = try NWListener(using: params, on: nwPort)
            var txt = NWTXTRecord()
            txt["id"] = IdentityManager.shared.deviceId
            txt["name"] = String(deviceName.prefix(48))
            txt["type"] = DeviceType.macos.rawValue
            txt["fp"] = String(IdentityManager.shared.fingerprint.prefix(16))
            txt["ver"] = "1"
            listener.service = NWListener.Service(name: deviceName, type: "_landrop._tcp", txtRecord: txt)

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    self.onServerStateChanged?(true, nil)
                case .failed(let err):
                    self.isRunning = false
                    self.onServerStateChanged?(false, err.localizedDescription)
                case .cancelled:
                    self.isRunning = false
                    self.onServerStateChanged?(false, nil)
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleIncomingConnection(conn)
            }

            self.listener = listener
            listener.start(queue: queue)
        } catch {
            self.isRunning = false
            self.onServerStateChanged?(false, error.localizedDescription)
        }
    }

    func stop(pauseReason: String? = nil) {
        listener?.cancel()
        listener = nil
        isRunning = false

        lock.lock()
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        lock.unlock()

        for fc in conns {
            if let reason = pauseReason {
                Task {
                    try? await fc.sendJSON(TransferPauseMessage(transferId: "", reason: reason))
                    fc.close()
                }
            } else {
                fc.close()
            }
        }
        onServerStateChanged?(false, nil)
    }

    private func removeActiveConnection(_ key: ObjectIdentifier) {
        lock.lock()
        activeConnections.removeValue(forKey: key)
        lock.unlock()
    }

    private func handleIncomingConnection(_ connection: NWConnection) {
        let framed = FramedConnection(connection: connection)
        let key = ObjectIdentifier(framed)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.lock.lock()
                self?.activeConnections[key] = framed
                self?.lock.unlock()
                Task {
                    await self?.runSession(framed: framed)
                    self?.removeActiveConnection(key)
                    framed.close()
                }
            case .failed, .cancelled:
                self?.removeActiveConnection(key)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func extractRemoteHost(_ connection: NWConnection) -> String {
        if case let .hostPort(host, _) = connection.endpoint {
            switch host {
            case .ipv4(let addr):
                return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
            case .ipv6(let addr):
                return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
            case .name(let name, _):
                return name
            @unknown default:
                return "unknown"
            }
        }
        return "unknown"
    }

    private func runSession(framed: FramedConnection) async {
        let remoteHost = extractRemoteHost(framed.connection)
        do {
            // 1. Expect HELLO
            let hello = try await framed.readJSON(HelloMessage.self)
            guard hello.type == "HELLO", hello.protocolVersion == 1 else {
                try? await framed.sendJSON(HelloAckMessage(
                    accepted: false,
                    deviceId: IdentityManager.shared.deviceId,
                    deviceName: await MainActor.run { PersistenceStore.shared.settings.deviceName },
                    deviceType: DeviceType.macos.rawValue,
                    fingerprint: IdentityManager.shared.fingerprint,
                    isTrusted: false,
                    acceptingTransfers: false,
                    clipboardEnabled: false,
                    error: "不支持的协议版本"
                ))
                return
            }

            guard let peerFingerprint = IdentityManager.shared.verifyPeerHello(
                certDerBase64: hello.certDerBase64,
                peerDeviceId: hello.deviceId,
                timestamp: hello.timestamp,
                signatureBase64: hello.signatureBase64
            ) else {
                try? await framed.sendJSON(HelloAckMessage(
                    accepted: false,
                    deviceId: IdentityManager.shared.deviceId,
                    deviceName: await MainActor.run { PersistenceStore.shared.settings.deviceName },
                    deviceType: DeviceType.macos.rawValue,
                    fingerprint: IdentityManager.shared.fingerprint,
                    isTrusted: false,
                    acceptingTransfers: false,
                    clipboardEnabled: false,
                    error: "签名校验失败"
                ))
                return
            }

            let peerType = DeviceType(rawValue: hello.deviceType) ?? .unknown
            let effectiveHost: String = {
                if hello.viaRelay == true {
                    if let claimed = hello.claimedHost, NetworkInfo.isPrivateLanIPv4(claimed) {
                        return claimed
                    }
                    return ""
                }
                return remoteHost
            }()
            let (settings, isTrusted) = await MainActor.run { () -> (AppSettings, Bool) in
                let store = PersistenceStore.shared
                let trusted = store.isTrusted(deviceId: hello.deviceId, fingerprint: peerFingerprint)
                if trusted {
                    store.upsertTrustedDevice(
                        deviceId: hello.deviceId,
                        name: hello.deviceName,
                        type: peerType,
                        fingerprint: peerFingerprint,
                        host: effectiveHost.isEmpty ? nil : effectiveHost,
                        port: hello.listenPort
                    )
                }
                return (store.settings, trusted)
            }

            try await framed.sendJSON(HelloAckMessage(
                accepted: true,
                deviceId: IdentityManager.shared.deviceId,
                deviceName: settings.deviceName,
                deviceType: DeviceType.macos.rawValue,
                fingerprint: IdentityManager.shared.fingerprint,
                isTrusted: isTrusted,
                acceptingTransfers: true,
                clipboardEnabled: settings.clipboardSyncEnabled,
                error: nil
            ))

            // 2. Dispatch subsequent commands on this connection
            while true {
                let (frameType, payload) = try await framed.readFrame()
                guard frameType == .json else { continue }
                let envelope = try JSONDecoder().decode(ProtocolEnvelope.self, from: payload)

                switch envelope.type {
                case "PING":
                    let (curSettings, curTrusted) = await MainActor.run {
                        (PersistenceStore.shared.settings,
                         PersistenceStore.shared.isTrusted(deviceId: hello.deviceId, fingerprint: peerFingerprint))
                    }
                    try await framed.sendJSON(PongMessage(
                        deviceId: IdentityManager.shared.deviceId,
                        deviceName: curSettings.deviceName,
                        deviceType: DeviceType.macos.rawValue,
                        fingerprint: IdentityManager.shared.fingerprint,
                        isTrusted: curTrusted,
                        acceptingTransfers: true,
                        clipboardEnabled: curSettings.clipboardSyncEnabled
                    ))

                case "PAIR_REQUEST":
                    let req = try JSONDecoder().decode(PairRequestMessage.self, from: payload)
                    await handlePairRequest(
                        framed: framed,
                        peerDeviceId: hello.deviceId,
                        peerName: req.deviceName,
                        peerType: peerType,
                        peerFingerprint: peerFingerprint,
                        remoteHost: effectiveHost.isEmpty ? remoteHost : effectiveHost,
                        peerPort: req.listenPort
                    )

                case "TRANSFER_OFFER":
                    let offer = try JSONDecoder().decode(TransferOfferMessage.self, from: payload)
                    try await handleTransferOffer(
                        framed: framed,
                        offer: offer,
                        peerDeviceId: hello.deviceId,
                        peerName: hello.deviceName,
                        peerType: peerType,
                        peerFingerprint: peerFingerprint,
                        remoteHost: effectiveHost.isEmpty ? remoteHost : effectiveHost,
                        peerPort: hello.listenPort
                    )

                case "TEXT_PUSH":
                    let textMsg = try JSONDecoder().decode(TextPushMessage.self, from: payload)
                    await handleTextPush(
                        framed: framed,
                        msg: textMsg,
                        peerDeviceId: hello.deviceId,
                        peerName: hello.deviceName,
                        peerType: peerType,
                        peerFingerprint: peerFingerprint,
                        remoteHost: effectiveHost.isEmpty ? remoteHost : effectiveHost,
                        peerPort: hello.listenPort
                    )

                default:
                    break
                }
            }
        } catch {
            // Normal EOF or cancelled connection ends session cleanly
        }
    }

    private func handlePairRequest(
        framed: FramedConnection,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        remoteHost: String,
        peerPort: Int
    ) async {
        let alreadyTrusted = await MainActor.run {
            PersistenceStore.shared.isTrusted(deviceId: peerDeviceId, fingerprint: peerFingerprint)
        }
        if alreadyTrusted {
            try? await framed.sendJSON(PairResponseMessage(accepted: true, trusted: true, reason: nil))
            return
        }

        let choice = await requestUserApproval(
            id: UUID().uuidString,
            peerDeviceId: peerDeviceId,
            peerName: peerName,
            peerType: peerType,
            peerFingerprint: peerFingerprint,
            peerHost: remoteHost,
            peerPort: peerPort,
            kind: .files,
            isPairOnly: true,
            fileSummary: "请求与本机建立白名单信任",
            totalBytes: 0,
            fileCount: 0,
            textPreview: nil
        )

        switch choice {
        case .acceptAndWhitelist, .acceptOnce:
            await MainActor.run {
                PersistenceStore.shared.upsertTrustedDevice(
                    deviceId: peerDeviceId,
                    name: peerName,
                    type: peerType,
                    fingerprint: peerFingerprint,
                    host: remoteHost,
                    port: peerPort
                )
            }
            try? await framed.sendJSON(PairResponseMessage(accepted: true, trusted: true, reason: nil))
        case .decline:
            try? await framed.sendJSON(PairResponseMessage(accepted: false, trusted: false, reason: "对方拒绝了配对请求"))
        }
    }

    private func handleTextPush(
        framed: FramedConnection,
        msg: TextPushMessage,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        remoteHost: String,
        peerPort: Int
    ) async {
        let (settings, trustedDevice) = await MainActor.run {
            (PersistenceStore.shared.settings, PersistenceStore.shared.trustedDevice(for: peerDeviceId))
        }
        guard settings.clipboardSyncEnabled else {
            try? await framed.sendJSON(TextAckMessage(
                transferId: msg.transferId,
                accepted: false,
                copied: false,
                reason: "对方已关闭剪贴板/文本互通功能"
            ))
            return
        }

        let isTrusted = trustedDevice?.fingerprint.lowercased() == peerFingerprint.lowercased()
        let autoAccept = isTrusted && settings.autoReceiveFromWhitelist && (trustedDevice?.autoReceive ?? true)

        var accepted = autoAccept
        if !autoAccept {
            let choice = await requestUserApproval(
                id: msg.transferId,
                peerDeviceId: peerDeviceId,
                peerName: trustedDevice?.displayName ?? peerName,
                peerType: peerType,
                peerFingerprint: peerFingerprint,
                peerHost: remoteHost,
                peerPort: peerPort,
                kind: .text,
                isPairOnly: false,
                fileSummary: "发来一段文本/链接",
                totalBytes: Int64(msg.text.utf8.count),
                fileCount: 1,
                textPreview: String(msg.text.prefix(180))
            )
            switch choice {
            case .acceptAndWhitelist:
                accepted = true
                await MainActor.run {
                    PersistenceStore.shared.upsertTrustedDevice(
                        deviceId: peerDeviceId,
                        name: peerName,
                        type: peerType,
                        fingerprint: peerFingerprint,
                        host: remoteHost,
                        port: peerPort
                    )
                }
            case .acceptOnce:
                accepted = true
            case .decline:
                accepted = false
            }
        }

        guard accepted else {
            try? await framed.sendJSON(TextAckMessage(
                transferId: msg.transferId,
                accepted: false,
                copied: false,
                reason: "对方拒绝接收文本"
            ))
            return
        }

        let shouldCopy = settings.autoCopyReceivedText && msg.copyToClipboard
        if shouldCopy {
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(msg.text, forType: .string)
            }
        }

        let record = TransferRecord(
            id: msg.transferId,
            direction: .receive,
            kind: .text,
            peerDeviceId: peerDeviceId,
            peerName: trustedDevice?.displayName ?? peerName,
            peerHost: remoteHost,
            peerPort: peerPort,
            peerFingerprint: peerFingerprint,
            items: [],
            textPreview: msg.text,
            totalBytes: Int64(msg.text.utf8.count),
            transferredBytes: Int64(msg.text.utf8.count),
            status: .completed,
            errorMessage: nil,
            startedAt: Date(),
            finishedAt: Date(),
            speedBytesPerSec: 0
        )
        onTextReceived?(record, msg.text, shouldCopy)

        try? await framed.sendJSON(TextAckMessage(
            transferId: msg.transferId,
            accepted: true,
            copied: shouldCopy,
            reason: nil
        ))
    }

    private func handleTransferOffer(
        framed: FramedConnection,
        offer: TransferOfferMessage,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        remoteHost: String,
        peerPort: Int
    ) async throws {
        let (settings, trustedDevice) = await MainActor.run {
            (PersistenceStore.shared.settings, PersistenceStore.shared.trustedDevice(for: peerDeviceId))
        }

        let isTrusted = trustedDevice?.fingerprint.lowercased() == peerFingerprint.lowercased()
        let displayPeerName = trustedDevice?.displayName ?? peerName
        let autoAccept = isTrusted && settings.autoReceiveFromWhitelist && (trustedDevice?.autoReceive ?? true)

        var addedToWhitelist = false
        if !autoAccept {
            let summary = offer.items.count == 1
                ? (offer.items.first?.fileName ?? "1 个文件")
                : "\(offer.items.first?.fileName ?? "文件") 等 \(offer.items.count) 项"
            let choice = await requestUserApproval(
                id: offer.transferId,
                peerDeviceId: peerDeviceId,
                peerName: displayPeerName,
                peerType: peerType,
                peerFingerprint: peerFingerprint,
                peerHost: remoteHost,
                peerPort: peerPort,
                kind: .files,
                isPairOnly: false,
                fileSummary: summary,
                totalBytes: offer.totalBytes,
                fileCount: offer.items.count,
                textPreview: nil
            )
            switch choice {
            case .acceptAndWhitelist:
                addedToWhitelist = true
                await MainActor.run {
                    PersistenceStore.shared.upsertTrustedDevice(
                        deviceId: peerDeviceId,
                        name: peerName,
                        type: peerType,
                        fingerprint: peerFingerprint,
                        host: remoteHost,
                        port: peerPort
                    )
                }
            case .acceptOnce:
                break
            case .decline:
                try await framed.sendJSON(TransferDecisionMessage(
                    transferId: offer.transferId,
                    accepted: false,
                    addedToWhitelist: false,
                    resumeOffsets: [:],
                    reason: "对方拒绝了文件传输"
                ))
                return
            }
        }

        // Calculate resume offsets from any existing .part files
        var resumeOffsets: [String: Int64] = [:]
        var initialTransferred: Int64 = 0
        var snapshots: [TransferFileSnapshot] = []

        for item in offer.items {
            let partURL = await MainActor.run {
                PersistenceStore.shared.partialFileURL(transferId: offer.transferId, itemId: item.itemId)
            }
            var offset: Int64 = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
               let fileSize = attrs[.size] as? Int64,
               fileSize > 0 && fileSize <= item.size {
                offset = fileSize
            }
            resumeOffsets[item.itemId] = offset
            initialTransferred += offset
            snapshots.append(TransferFileSnapshot(
                itemId: item.itemId,
                fileName: item.fileName,
                relativePath: item.relativePath,
                size: item.size,
                transferredBytes: offset,
                sha256: item.sha256,
                localPath: nil,
                savedPath: nil
            ))
        }

        try await framed.sendJSON(TransferDecisionMessage(
            transferId: offer.transferId,
            accepted: true,
            addedToWhitelist: addedToWhitelist,
            resumeOffsets: resumeOffsets,
            reason: nil
        ))

        let startTime = Date()
        var record = TransferRecord(
            id: offer.transferId,
            direction: .receive,
            kind: .files,
            peerDeviceId: peerDeviceId,
            peerName: displayPeerName,
            peerHost: remoteHost,
            peerPort: peerPort,
            peerFingerprint: peerFingerprint,
            items: snapshots,
            textPreview: nil,
            totalBytes: offer.totalBytes,
            transferredBytes: initialTransferred,
            status: .inProgress,
            errorMessage: nil,
            startedAt: startTime,
            finishedAt: nil,
            speedBytesPerSec: 0
        )
        onTransferUpdated?(record)

        let saveDirURL = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: saveDirURL, withIntermediateDirectories: true)

        var bytesThisSession: Int64 = 0
        var lastUIUpdate = Date.distantPast

        do {
            var completedItems = 0
            while completedItems < offer.items.count {
                let (frameType, payload) = try await framed.readFrame()
                guard frameType == .json else { continue }
                let env = try JSONDecoder().decode(ProtocolEnvelope.self, from: payload)

                if env.type == "TRANSFER_PAUSE" {
                    record.status = .paused
                    record.errorMessage = "对方已暂停传输，等待恢复"
                    onTransferUpdated?(record)
                    return
                }
                if env.type == "TRANSFER_CANCEL" {
                    record.status = .cancelled
                    record.finishedAt = Date()
                    onTransferFinished?(record)
                    return
                }
                if env.type == "TRANSFER_COMPLETE" {
                    break
                }
                guard env.type == "ITEM_START" else { continue }

                let itemStart = try JSONDecoder().decode(ItemStartMessage.self, from: payload)
                guard let itemIdx = offer.items.firstIndex(where: { $0.itemId == itemStart.itemId }) else {
                    continue
                }
                let item = offer.items[itemIdx]
                let partURL = await MainActor.run {
                    PersistenceStore.shared.partialFileURL(transferId: offer.transferId, itemId: item.itemId)
                }

                if !FileManager.default.fileExists(atPath: partURL.path) {
                    FileManager.default.createFile(atPath: partURL.path, contents: nil)
                }

                let handle = try FileHandle(forUpdating: partURL)
                defer { try? handle.close() }

                let resumeOffset = max(0, itemStart.offset)
                try handle.truncate(atOffset: UInt64(resumeOffset))
                try handle.seekToEnd()

                var itemWritten = resumeOffset

                // Stream DATA frames until ITEM_END
                var expectedSha = item.sha256
                while true {
                    let (fType, fPayload) = try await framed.readFrame()
                    if fType == .data {
                        try handle.write(contentsOf: fPayload)
                        let n = Int64(fPayload.count)
                        itemWritten += n
                        bytesThisSession += n
                        record.items[itemIdx].transferredBytes = itemWritten
                        record.transferredBytes = record.items.reduce(0) { $0 + $1.transferredBytes }

                        let now = Date()
                        if now.timeIntervalSince(lastUIUpdate) >= 0.15 {
                            let elapsed = max(0.05, now.timeIntervalSince(startTime))
                            record.speedBytesPerSec = Double(bytesThisSession) / elapsed
                            onTransferUpdated?(record)
                            lastUIUpdate = now
                        }
                    } else {
                        let innerEnv = try JSONDecoder().decode(ProtocolEnvelope.self, from: fPayload)
                        if innerEnv.type == "ITEM_END" {
                            let endMsg = try JSONDecoder().decode(ItemEndMessage.self, from: fPayload)
                            if !endMsg.sha256.isEmpty {
                                expectedSha = endMsg.sha256
                            }
                            break
                        } else if innerEnv.type == "TRANSFER_PAUSE" {
                            try? handle.synchronize()
                            record.status = .paused
                            record.errorMessage = "传输已暂停（已保存断点）"
                            onTransferUpdated?(record)
                            return
                        } else if innerEnv.type == "TRANSFER_CANCEL" {
                            try? FileManager.default.removeItem(at: partURL)
                            record.status = .cancelled
                            record.finishedAt = Date()
                            onTransferFinished?(record)
                            return
                        }
                    }
                }

                try handle.synchronize()
                try handle.close()

                // Verify SHA-256
                if !expectedSha.isEmpty {
                    let computed = try Self.sha256File(at: partURL)
                    guard computed.lowercased() == expectedSha.lowercased() else {
                        try? FileManager.default.removeItem(at: partURL)
                        try await framed.sendJSON(ItemAckMessage(
                            transferId: offer.transferId,
                            itemId: item.itemId,
                            ok: false,
                            savedName: nil,
                            error: "SHA-256 校验失败"
                        ))
                        throw LanDropError.checksumMismatch
                    }
                }

                // Commit to Downloads root (preserving subfolders if folder transfer, auto-renaming collisions)
                let relComponents = PathSanitizer.sanitizeRelativePath(item.relativePath, fallbackName: item.fileName)
                let destURL = PathSanitizer.uniqueDestinationURL(in: saveDirURL, relativeComponents: relComponents)
                try FileManager.default.moveItem(at: partURL, to: destURL)

                record.items[itemIdx].savedPath = destURL.path
                record.items[itemIdx].transferredBytes = item.size
                record.transferredBytes = record.items.reduce(0) { $0 + $1.transferredBytes }
                completedItems += 1

                try await framed.sendJSON(ItemAckMessage(
                    transferId: offer.transferId,
                    itemId: item.itemId,
                    ok: true,
                    savedName: destURL.lastPathComponent,
                    error: nil
                ))
                onTransferUpdated?(record)
            }

            // Optionally consume trailing TRANSFER_COMPLETE if still queued
            record.status = .completed
            record.finishedAt = Date()
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            record.speedBytesPerSec = Double(bytesThisSession) / elapsed
            onTransferFinished?(record)
        } catch {
            // Keep .part files on disconnect so sender can resume!
            record.status = .paused
            record.errorMessage = "连接中断，已保留断点可续传"
            onTransferUpdated?(record)
            throw error
        }
    }

    private func requestUserApproval(
        id: String,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        peerHost: String,
        peerPort: Int,
        kind: TransferKind,
        isPairOnly: Bool,
        fileSummary: String,
        totalBytes: Int64,
        fileCount: Int,
        textPreview: String?
    ) async -> ApprovalChoice {
        await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (ApprovalChoice) -> Void = { choice in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: choice)
            }

            let req = PendingApprovalRequest(
                id: id,
                peerDeviceId: peerDeviceId,
                peerName: peerName,
                peerType: peerType,
                peerFingerprint: peerFingerprint,
                peerHost: peerHost,
                peerPort: peerPort,
                kind: kind,
                isPairOnly: isPairOnly,
                fileSummary: fileSummary,
                totalBytes: totalBytes,
                fileCount: fileCount,
                textPreview: textPreview,
                respond: finish
            )

            onRequestApproval?(req)

            // 60-second safety timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                finish(.decline)
            }
        }
    }

    static func sha256File(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

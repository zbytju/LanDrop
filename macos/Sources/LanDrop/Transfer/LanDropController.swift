import Foundation
import AppKit
import Combine

struct ResumableOutgoingJob {
    let transferId: String
    let peerDeviceId: String
    let peerName: String
    let host: String
    let port: Int
    let fingerprint: String?
    let fileURLs: [URL]
}

@MainActor
final class LanDropController: ObservableObject {
    static let shared = LanDropController()

    @Published private(set) var isServerRunning = false
    @Published private(set) var serverError: String?
    @Published private(set) var isManuallyPaused = false
    @Published private(set) var isPausedBySystem = false
    @Published private(set) var pauseBannerMessage: String?
    @Published var pendingApprovals: [PendingApprovalRequest] = []
    @Published var pendingQuickSendURLs: [URL] = []
    @Published var localInterfaces: [LocalNetworkInterface] = []
    @Published var toastMessage: String?
    @Published private(set) var isRelayServerRunning = false
    @Published private(set) var relayServerError: String?
    @Published private(set) var relayActiveSessions = 0
    @Published private(set) var relayTotalBytes: Int64 = 0

    var onApprovalArrived: (() -> Void)?

    let store = PersistenceStore.shared
    let discovery = DiscoveryManager()
    let lidMonitor = LidSleepMonitor()

    private let server = LanDropServer()
    private let relayServer = LanDropRelayServer()
    private let client = LanDropClient()
    private var activeSendFlags: [String: (pause: ThreadSafeBox<Bool>, cancel: ThreadSafeBox<Bool>)] = [:]
    private var resumableJobs: [String: ResumableOutgoingJob] = [:]
    private var appNapActivity: NSObjectProtocol?

    var isEffectivelyPaused: Bool {
        isManuallyPaused || isPausedBySystem
    }

    var onlinePeers: [DiscoveredPeer] {
        discovery.peers
    }

    var onlineTrustedPeers: [DiscoveredPeer] {
        discovery.peers.filter { store.trustedDevice(for: $0.deviceId) != nil }
    }

    private init() {
        wireCallbacks()
        refreshNetworkInterfaces()
    }

    func startAll() {
        _ = PhysicalInterfaceTracker.shared
        NotificationManager.shared.setup()
        lidMonitor.start()
        refreshNetworkInterfaces()
        if !isEffectivelyPaused {
            startNetworkServices()
        }
    }

    func refreshNetworkInterfaces() {
        let latest = NetworkInfo.localIPv4Interfaces()
        if latest != localInterfaces {
            localInterfaces = latest
        }
    }

    func restartServerIfNeeded() {
        refreshNetworkInterfaces()
        guard !isEffectivelyPaused else { return }
        startNetworkServices()
    }

    func toggleManualPause() {
        isManuallyPaused.toggle()
        if isManuallyPaused {
            pauseBannerMessage = "你已手动暂停服务"
            pauseAllActiveTransfers(reason: "USER_PAUSED")
            server.stop(pauseReason: "USER_PAUSED")
            relayServer.stop()
            discovery.stop()
        } else if !isPausedBySystem {
            pauseBannerMessage = nil
            startNetworkServices()
            resumePausedJobsIfAllowed()
        }
    }

    private func startNetworkServices() {
        serverError = nil
        server.start(port: store.settings.listenPort, deviceName: store.settings.deviceName)
        syncRelayServerState()
        discovery.start()
    }

    func syncRelayServerState() {
        if isEffectivelyPaused || !store.settings.relayServerEnabled {
            relayServer.stop()
            relayServerError = nil
            return
        }
        if store.settings.relayServerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.settings.relayServerToken = LanDropRelayServer.generateRandomToken()
        }
        relayServerError = nil
        relayServer.start(port: store.settings.relayServerPort, token: store.settings.relayServerToken)
    }

    func regenerateRelayServerToken() {
        store.settings.relayServerToken = LanDropRelayServer.generateRandomToken()
        syncRelayServerState()
        showToast("已重新生成中继口令")
    }

    func relayConfigQrString() -> String {
        let ips = localInterfaces.isEmpty ? NetworkInfo.localIPv4Interfaces().map(\.ip) : localInterfaces.map(\.ip)
        let payload = QrRelayPayload(
            v: 1,
            kind: "relay",
            name: store.settings.deviceName,
            ips: ips,
            port: store.settings.relayServerPort,
            token: store.settings.relayServerToken
        )
        if let data = try? JSONEncoder().encode(payload),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return ""
    }

    func testRelayClientConnection(host: String, port: Int, token: String) async -> Result<Void, Error> {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, port >= 1024, port <= 65535 else {
            return .failure(LanDropError.connectionFailed("请输入有效的中继 IP 与端口"))
        }
        let bypass = store.settings.bypassTunForLan
        do {
            try await LanDropRelayClient.pingRelay(
                relayHost: trimmed,
                relayPort: port,
                relayToken: token,
                bypassTun: bypass
            )
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private func wireCallbacks() {
        lidMonitor.onPauseStateChanged = { [weak self] shouldPause, reason in
            guard let self else { return }
            self.isPausedBySystem = shouldPause
            if shouldPause {
                self.pauseBannerMessage = reason ?? "合盖/休眠自动暂停中"
                self.pauseAllActiveTransfers(reason: "LID_CLOSED")
                self.server.stop(pauseReason: "LID_CLOSED")
                self.relayServer.stop()
                self.discovery.stop()
            } else if !self.isManuallyPaused {
                self.pauseBannerMessage = nil
                self.refreshNetworkInterfaces()
                // Brief delay after wake so Wi-Fi/Ethernet interfaces settle
                Task {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !self.isEffectivelyPaused else { return }
                    self.startNetworkServices()
                    if self.store.settings.autoResumeOnWake {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        self.resumePausedJobsIfAllowed()
                    }
                }
            }
        }

        server.onServerStateChanged = { [weak self] running, err in
            Task { @MainActor in
                self?.isServerRunning = running
                self?.serverError = err
            }
        }

        relayServer.onStateChanged = { [weak self] running, err in
            Task { @MainActor in
                self?.isRelayServerRunning = running
                self?.relayServerError = err
            }
        }

        relayServer.onStatsChanged = { [weak self] active, totalBytes in
            Task { @MainActor in
                self?.relayActiveSessions = active
                self?.relayTotalBytes = totalBytes
            }
        }

        server.onRequestApproval = { [weak self] req in
            Task { @MainActor in
                guard let self else { return }
                self.pendingApprovals.append(req)
                self.onApprovalArrived?()
                NSApp.activate(ignoringOtherApps: true)
                NotificationManager.shared.notify(
                    title: "收到来自 \(req.peerName) 的请求",
                    body: req.fileSummary,
                    silent: false
                )
            }
        }

        server.onTransferUpdated = { [weak self] record in
            Task { @MainActor in
                self?.store.upsertTransfer(record)
                self?.updateAppNapAssertion()
            }
        }

        server.onTransferFinished = { [weak self] record in
            Task { @MainActor in
                guard let self else { return }
                self.store.upsertTransfer(record)
                self.updateAppNapAssertion()
                if record.status == .completed {
                    let firstSaved = record.items.first?.savedPath
                    NotificationManager.shared.notify(
                        title: "已接收来自 \(record.peerName) 的文件",
                        body: record.summaryTitle,
                        silent: self.store.settings.silentNotifications,
                        revealFilePath: firstSaved
                    )
                }
            }
        }

        server.onTextReceived = { [weak self] record, text, copied in
            Task { @MainActor in
                guard let self else { return }
                self.store.upsertTransfer(record)
                let suffix = copied ? "（已自动复制到剪贴板）" : ""
                NotificationManager.shared.notify(
                    title: "收到来自 \(record.peerName) 的文本\(suffix)",
                    body: String(text.prefix(120)),
                    silent: self.store.settings.silentNotifications
                )
            }
        }

        discovery.onTrustedDeviceCameOnline = { [weak self] dev, peer in
            guard let self else { return }
            NotificationManager.shared.notify(
                title: "白名单设备已上线",
                body: "\(dev.displayName) (\(peer.host)) 已连接到局域网",
                silent: self.store.settings.silentNotifications
            )
        }
    }

    func resolveApproval(id: String, choice: ApprovalChoice) {
        guard let idx = pendingApprovals.firstIndex(where: { $0.id == id }) else { return }
        let req = pendingApprovals.remove(at: idx)
        req.respond(choice)
    }

    // MARK: - Outgoing Actions

    func addAndProbeManualIP(host: String, port: Int, label: String?, sendPairRequest: Bool) async -> Result<PongMessage, Error> {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        store.addManualEndpoint(host: trimmed, port: port, label: label)
        do {
            let pong = try await discovery.probeSingleManualIP(host: trimmed, port: port)
            store.addManualEndpoint(
                host: trimmed,
                port: port,
                label: label,
                deviceId: pong.deviceId,
                deviceName: pong.deviceName
            )
            if sendPairRequest && !pong.isTrusted {
                let (_, resp) = try await client.pairRequest(host: trimmed, port: port, expectedFingerprint: pong.fingerprint)
                if resp.accepted {
                    store.upsertTrustedDevice(
                        deviceId: pong.deviceId,
                        name: pong.deviceName,
                        type: DeviceType(rawValue: pong.deviceType) ?? .unknown,
                        fingerprint: pong.fingerprint,
                        host: trimmed,
                        port: port
                    )
                }
            }
            return .success(pong)
        } catch {
            return .failure(error)
        }
    }

    func sendPairRequest(to peer: DiscoveredPeer) {
        Task {
            do {
                let (ack, resp) = try await client.pairRequest(host: peer.host, port: peer.port, expectedFingerprint: peer.fingerprint)
                if resp.accepted {
                    store.upsertTrustedDevice(
                        deviceId: ack.deviceId,
                        name: ack.deviceName,
                        type: DeviceType(rawValue: ack.deviceType) ?? peer.deviceType,
                        fingerprint: ack.fingerprint,
                        host: peer.host,
                        port: peer.port
                    )
                    showToast("已与 \(ack.deviceName) 建立白名单信任")
                } else {
                    showToast(resp.reason ?? "对方拒绝了配对")
                }
            } catch {
                showToast("配对失败：\(error.localizedDescription)")
            }
        }
    }

    func sendFiles(_ urls: [URL], to peer: DiscoveredPeer, existingTransferId: String? = nil) {
        guard !urls.isEmpty else { return }
        let trusted = store.trustedDevice(for: peer.deviceId)
        let transferId = existingTransferId ?? UUID().uuidString.lowercased()
        let displayName = trusted?.displayName ?? peer.deviceName

        let job = ResumableOutgoingJob(
            transferId: transferId,
            peerDeviceId: peer.deviceId,
            peerName: displayName,
            host: peer.host,
            port: peer.port,
            fingerprint: trusted?.fingerprint ?? peer.fingerprint,
            fileURLs: urls
        )
        resumableJobs[transferId] = job

        let pauseFlag = ThreadSafeBox(false)
        let cancelFlag = ThreadSafeBox(false)
        activeSendFlags[transferId] = (pauseFlag, cancelFlag)

        var initialRecord = TransferRecord(
            id: transferId,
            direction: .send,
            kind: .files,
            peerDeviceId: peer.deviceId,
            peerName: displayName,
            peerHost: peer.host,
            peerPort: peer.port,
            peerFingerprint: job.fingerprint,
            items: urls.enumerated().map { idx, u in
                TransferFileSnapshot(
                    itemId: "\(idx)",
                    fileName: u.lastPathComponent,
                    relativePath: u.lastPathComponent,
                    size: 0,
                    transferredBytes: 0,
                    sha256: nil,
                    localPath: u.path,
                    savedPath: nil
                )
            },
            textPreview: nil,
            totalBytes: 0,
            transferredBytes: 0,
            status: .preparing,
            errorMessage: nil,
            startedAt: Date(),
            finishedAt: nil,
            speedBytesPerSec: 0
        )
        store.upsertTransfer(initialRecord)
        updateAppNapAssertion()

        let clientRef = self.client
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let prepared = try clientRef.prepareItems(from: urls)
                guard !prepared.isEmpty else {
                    throw LanDropError.rejected("未找到可发送的有效文件")
                }
                let totalBytes = prepared.reduce(Int64(0)) { $0 + $1.size }
                let snapshots = prepared.map {
                    TransferFileSnapshot(
                        itemId: $0.itemId,
                        fileName: $0.fileName,
                        relativePath: $0.relativePath,
                        size: $0.size,
                        transferredBytes: 0,
                        sha256: $0.sha256,
                        localPath: $0.fileURL.path,
                        savedPath: nil
                    )
                }

                await MainActor.run {
                    initialRecord.items = snapshots
                    initialRecord.totalBytes = totalBytes
                    initialRecord.status = .waitingApproval
                    self.store.upsertTransfer(initialRecord)
                }

                try await clientRef.sendPreparedItems(
                    host: peer.host,
                    port: peer.port,
                    expectedFingerprint: job.fingerprint,
                    transferId: transferId,
                    items: prepared,
                    shouldPause: { pauseFlag.get() },
                    shouldCancel: { cancelFlag.get() },
                    onConnected: { _ in
                        Task { @MainActor in
                            initialRecord.status = .inProgress
                            self.store.upsertTransfer(initialRecord)
                        }
                    },
                    onProgress: { itemId, itemBytes, totalSent, speed in
                        Task { @MainActor in
                            if let i = initialRecord.items.firstIndex(where: { $0.itemId == itemId }) {
                                initialRecord.items[i].transferredBytes = itemBytes
                            }
                            initialRecord.transferredBytes = totalSent
                            initialRecord.speedBytesPerSec = speed
                            initialRecord.status = .inProgress
                            self.store.upsertTransfer(initialRecord)
                        }
                    }
                )

                await MainActor.run {
                    initialRecord.status = .completed
                    initialRecord.transferredBytes = totalBytes
                    initialRecord.finishedAt = Date()
                    self.store.upsertTransfer(initialRecord)
                    self.activeSendFlags.removeValue(forKey: transferId)
                    self.resumableJobs.removeValue(forKey: transferId)
                    self.updateAppNapAssertion()
                    NotificationManager.shared.notify(
                        title: "发送完成 -> \(displayName)",
                        body: initialRecord.summaryTitle,
                        silent: self.store.settings.silentNotifications
                    )
                }
            } catch LanDropError.pausedBySystem {
                await MainActor.run {
                    initialRecord.status = .paused
                    initialRecord.errorMessage = "已暂停（开盖或点击续传将从断点继续）"
                    self.store.upsertTransfer(initialRecord)
                    self.activeSendFlags.removeValue(forKey: transferId)
                    self.updateAppNapAssertion()
                }
            } catch LanDropError.cancelled {
                await MainActor.run {
                    initialRecord.status = .cancelled
                    initialRecord.finishedAt = Date()
                    self.store.upsertTransfer(initialRecord)
                    self.activeSendFlags.removeValue(forKey: transferId)
                    self.resumableJobs.removeValue(forKey: transferId)
                    self.updateAppNapAssertion()
                }
            } catch {
                await MainActor.run {
                    initialRecord.status = .failed
                    initialRecord.errorMessage = error.localizedDescription
                    initialRecord.finishedAt = Date()
                    self.store.upsertTransfer(initialRecord)
                    self.activeSendFlags.removeValue(forKey: transferId)
                    self.updateAppNapAssertion()
                    self.showToast("发送失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func sendText(_ text: String, to peer: DiscoveredPeer, copyToClipboard: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard store.settings.clipboardSyncEnabled else {
            showToast("你已在设置中关闭剪贴板/文本互通")
            return
        }

        let transferId = UUID().uuidString.lowercased()
        let trusted = store.trustedDevice(for: peer.deviceId)
        let displayName = trusted?.displayName ?? peer.deviceName

        Task {
            do {
                let (_, ack) = try await client.sendText(
                    host: peer.host,
                    port: peer.port,
                    expectedFingerprint: trusted?.fingerprint ?? peer.fingerprint,
                    transferId: transferId,
                    text: text,
                    copyToClipboard: copyToClipboard
                )
                let record = TransferRecord(
                    id: transferId,
                    direction: .send,
                    kind: .text,
                    peerDeviceId: peer.deviceId,
                    peerName: displayName,
                    peerHost: peer.host,
                    peerPort: peer.port,
                    peerFingerprint: trusted?.fingerprint ?? peer.fingerprint,
                    items: [],
                    textPreview: text,
                    totalBytes: Int64(text.utf8.count),
                    transferredBytes: ack.accepted ? Int64(text.utf8.count) : 0,
                    status: ack.accepted ? .completed : .declined,
                    errorMessage: ack.reason,
                    startedAt: Date(),
                    finishedAt: Date(),
                    speedBytesPerSec: 0
                )
                store.upsertTransfer(record)
                if ack.accepted {
                    showToast(ack.copied ? "已发送并同步到 \(displayName) 剪贴板" : "已发送文本到 \(displayName)")
                } else {
                    showToast(ack.reason ?? "对方拒绝接收文本")
                }
            } catch {
                showToast("文本发送失败：\(error.localizedDescription)")
            }
        }
    }

    func sendCurrentClipboard(to peer: DiscoveredPeer) {
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else {
            showToast("当前剪贴板没有文本内容")
            return
        }
        sendText(str, to: peer, copyToClipboard: true)
    }

    func retryOrResume(record: TransferRecord) {
        guard record.direction == .send, record.kind == .files else { return }
        let urls: [URL]
        if let job = resumableJobs[record.id] {
            urls = job.fileURLs
        } else {
            urls = record.items.compactMap { $0.localPath.map { URL(fileURLWithPath: $0) } }
        }
        guard !urls.isEmpty else {
            showToast("无法找到原始本地文件")
            return
        }
        let targetPeer = discovery.peers.first(where: { $0.deviceId == record.peerDeviceId }) ?? DiscoveredPeer(
            id: record.peerDeviceId,
            deviceId: record.peerDeviceId,
            deviceName: record.peerName,
            deviceType: .unknown,
            host: record.peerHost,
            port: record.peerPort,
            fingerprint: record.peerFingerprint,
            source: .manualIP,
            isOnline: true,
            acceptingTransfers: true,
            clipboardEnabled: true,
            lastSeen: Date()
        )
        sendFiles(urls, to: targetPeer, existingTransferId: record.id)
    }

    func cancelTransfer(id: String) {
        activeSendFlags[id]?.cancel.set(true)
        resumableJobs.removeValue(forKey: id)
    }

    func pauseAllActiveTransfers(reason: String) {
        for (_, flags) in activeSendFlags {
            flags.pause.set(true)
        }
    }

    private func resumePausedJobsIfAllowed() {
        let pausedRecords = store.transferHistory.filter { $0.direction == .send && $0.status == .paused }
        for rec in pausedRecords where resumableJobs[rec.id] != nil {
            retryOrResume(record: rec)
        }
    }

    func qrPairingString() -> String {
        // Pure read — NEVER mutate @Published properties inside a SwiftUI body call!
        let ips = localInterfaces.isEmpty ? NetworkInfo.localIPv4Interfaces().map(\.ip) : localInterfaces.map(\.ip)
        let payload = QrPairingPayload(
            v: 1,
            id: IdentityManager.shared.deviceId,
            name: store.settings.deviceName,
            type: DeviceType.macos.rawValue,
            ips: ips,
            port: store.settings.listenPort,
            fp: IdentityManager.shared.fingerprint
        )
        if let data = try? JSONEncoder().encode(payload),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return ""
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self.toastMessage == message {
                self.toastMessage = nil
            }
        }
    }

    private func updateAppNapAssertion() {
        let hasActive = store.transferHistory.contains { $0.status == .inProgress || $0.status == .preparing }
        if hasActive && appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "LanDrop active LAN file transfer"
            )
        } else if !hasActive, let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivity = nil
        }
    }
}

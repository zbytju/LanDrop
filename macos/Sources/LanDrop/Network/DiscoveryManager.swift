import Foundation
import Network

@MainActor
final class DiscoveryManager: ObservableObject {
    @Published private(set) var peers: [DiscoveredPeer] = []
    @Published private(set) var isScanning = false

    private var browser: NWBrowser?
    private let browserQueue = DispatchQueue(label: "com.landrop.discovery")
    private let client = LanDropClient()
    private let udpDiscovery = UdpDiscoveryService()
    private var mdnsPeers: [String: DiscoveredPeer] = [:]
    private var udpPeers: [String: DiscoveredPeer] = [:]
    private var manualPeers: [String: DiscoveredPeer] = [:]
    private var probeTimer: Timer?
    private var previouslyOnlineTrustedIds: Set<String> = []

    var onTrustedDeviceCameOnline: ((TrustedDevice, DiscoveredPeer) -> Void)?

    func start() {
        stop()
        isScanning = true
        startBonjourBrowser()
        startUdpDiscovery()
        probeManualEndpointsNow()
        probeTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.udpDiscovery.sendProbeBroadcast()
                self?.probeManualEndpointsNow()
            }
        }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        udpDiscovery.stop()
        probeTimer?.invalidate()
        probeTimer = nil
        isScanning = false
        mdnsPeers.removeAll()
        udpPeers.removeAll()
        manualPeers.removeAll()
        peers = []
    }

    func refreshNow() {
        if browser == nil {
            startBonjourBrowser()
        }
        udpDiscovery.sendProbeBroadcast()
        probeManualEndpointsNow()
    }

    private func startUdpDiscovery() {
        let deviceName = PersistenceStore.shared.settings.deviceName
        let listenPort = PersistenceStore.shared.settings.listenPort
        udpDiscovery.getLocalAnnouncement = {
            (IdentityManager.shared.deviceId, deviceName, listenPort, IdentityManager.shared.fingerprint)
        }
        udpDiscovery.onPeerDiscovered = { [weak self] dev in
            Task { @MainActor in
                guard let self else { return }
                let peer = DiscoveredPeer(
                    id: dev.deviceId,
                    deviceId: dev.deviceId,
                    deviceName: dev.deviceName,
                    deviceType: dev.deviceType,
                    host: dev.host,
                    port: dev.port,
                    fingerprint: dev.fingerprint.isEmpty ? nil : dev.fingerprint,
                    source: .mdns,
                    isOnline: true,
                    acceptingTransfers: true,
                    clipboardEnabled: true,
                    lastSeen: Date()
                )
                self.udpPeers[dev.deviceId] = peer
                self.rebuildMergedPeers()
            }
        }
        udpDiscovery.start()
    }

    private func startBonjourBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_landrop._tcp", domain: nil)
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                await self?.handleBrowseResults(results)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor in
                    self?.isScanning = false
                }
            }
        }
        self.browser = browser
        browser.start(queue: browserQueue)
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) async {
        var activeIds: Set<String> = []
        for result in results {
            var txtId = ""
            var txtName = ""
            var txtType = DeviceType.unknown
            var txtFp: String?

            if case let .bonjour(record) = result.metadata {
                txtId = record["id"] ?? ""
                txtName = record["name"] ?? ""
                txtType = DeviceType(rawValue: record["type"] ?? "") ?? .unknown
                txtFp = record["fp"]
            }

            // Skip self
            if txtId == IdentityManager.shared.deviceId { continue }

            // Resolve endpoint to IP + port
            if let resolved = await resolveEndpoint(result.endpoint) {
                let peerId = txtId.isEmpty ? "\(resolved.host):\(resolved.port)" : txtId
                activeIds.insert(peerId)
                let peer = DiscoveredPeer(
                    id: peerId,
                    deviceId: peerId,
                    deviceName: txtName.isEmpty ? resolved.host : txtName,
                    deviceType: txtType,
                    host: resolved.host,
                    port: resolved.port,
                    fingerprint: txtFp,
                    source: .mdns,
                    isOnline: true,
                    acceptingTransfers: true,
                    clipboardEnabled: true,
                    lastSeen: Date()
                )
                mdnsPeers[peerId] = peer
            }
        }

        // Remove mDNS peers no longer advertised
        for key in Array(mdnsPeers.keys) where !activeIds.contains(key) {
            mdnsPeers.removeValue(forKey: key)
        }
        rebuildMergedPeers()
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint) async -> (host: String, port: Int)? {
        await withCheckedContinuation { cont in
            let conn = NWConnection(to: endpoint, using: .tcp)
            let done = ThreadSafeBox(false)
            let finish: ((String, Int)?) -> Void = { result in
                if done.getAndSet(true) { return }
                conn.cancel()
                cont.resume(returning: result)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let remote = conn.currentPath?.remoteEndpoint,
                       case let .hostPort(host, port) = remote {
                        let hostStr: String
                        switch host {
                        case .ipv4(let v4): hostStr = "\(v4)".components(separatedBy: "%").first ?? "\(v4)"
                        case .ipv6(let v6): hostStr = "\(v6)".components(separatedBy: "%").first ?? "\(v6)"
                        case .name(let n, _): hostStr = n
                        @unknown default: hostStr = ""
                        }
                        if !hostStr.isEmpty {
                            finish((hostStr, Int(port.rawValue)))
                            return
                        }
                    }
                    finish(nil)
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: browserQueue)
            browserQueue.asyncAfter(deadline: .now() + 2.5) {
                finish(nil)
            }
        }
    }

    func probeManualEndpointsNow() {
        let store = PersistenceStore.shared
        // Combine explicit manual endpoints + last known IPs of trusted devices
        var targets: [(host: String, port: Int, expectedFp: String?, endpointId: String)] = []
        var seen: Set<String> = []

        for ep in store.manualEndpoints {
            let key = "\(ep.host):\(ep.port)"
            if seen.insert(key).inserted {
                let expectedFp = ep.lastKnownDeviceId.flatMap { store.trustedDevice(for: $0)?.fingerprint }
                targets.append((ep.host, ep.port, expectedFp, ep.id))
            }
        }
        for dev in store.trustedDevices {
            if let host = dev.lastHost, !host.isEmpty {
                let key = "\(host):\(dev.lastPort)"
                if seen.insert(key).inserted {
                    targets.append((host, dev.lastPort, dev.fingerprint, key))
                }
            }
        }

        Task {
            await withTaskGroup(of: (String, DiscoveredPeer?).self) { group in
                for target in targets {
                    group.addTask { [client] in
                        do {
                            let (pong, usedRelay) = try await client.ping(
                                host: target.host,
                                port: target.port,
                                expectedFingerprint: target.expectedFp,
                                timeoutSeconds: 1.8
                            )
                            if pong.deviceId == IdentityManager.shared.deviceId {
                                return (target.endpointId, nil)
                            }
                            let peer = DiscoveredPeer(
                                id: pong.deviceId,
                                deviceId: pong.deviceId,
                                deviceName: pong.deviceName,
                                deviceType: DeviceType(rawValue: pong.deviceType) ?? .unknown,
                                host: target.host,
                                port: target.port,
                                fingerprint: pong.fingerprint,
                                source: .manualIP,
                                isOnline: true,
                                acceptingTransfers: pong.acceptingTransfers,
                                clipboardEnabled: pong.clipboardEnabled,
                                lastSeen: Date(),
                                viaRelay: usedRelay
                            )
                            return (target.endpointId, peer)
                        } catch {
                            return (target.endpointId, nil)
                        }
                    }
                }

                var freshManual: [String: DiscoveredPeer] = [:]
                for await (_, maybePeer) in group {
                    if let peer = maybePeer {
                        freshManual[peer.deviceId] = peer
                        // Update manual endpoint cache
                        if let idx = PersistenceStore.shared.manualEndpoints.firstIndex(where: {
                            $0.host == peer.host && $0.port == peer.port
                        }) {
                            PersistenceStore.shared.manualEndpoints[idx].lastKnownDeviceId = peer.deviceId
                            PersistenceStore.shared.manualEndpoints[idx].lastKnownName = peer.deviceName
                        }
                    }
                }
                self.manualPeers = freshManual
                self.rebuildMergedPeers()
            }
        }
    }

    func probeSingleManualIP(host: String, port: Int) async throws -> PongMessage {
        let (pong, usedRelay) = try await client.ping(host: host, port: port, expectedFingerprint: nil, timeoutSeconds: 2.5)
        let peer = DiscoveredPeer(
            id: pong.deviceId,
            deviceId: pong.deviceId,
            deviceName: pong.deviceName,
            deviceType: DeviceType(rawValue: pong.deviceType) ?? .unknown,
            host: host,
            port: port,
            fingerprint: pong.fingerprint,
            source: .manualIP,
            isOnline: true,
            acceptingTransfers: pong.acceptingTransfers,
            clipboardEnabled: pong.clipboardEnabled,
            lastSeen: Date(),
            viaRelay: usedRelay
        )
        manualPeers[peer.deviceId] = peer
        rebuildMergedPeers()
        return pong
    }

    private func rebuildMergedPeers() {
        var merged: [String: DiscoveredPeer] = mdnsPeers
        for (id, peer) in udpPeers {
            merged[id] = peer
        }
        for (id, peer) in manualPeers {
            // Manual IP probe provides richer live status (full fingerprint & flags)
            merged[id] = peer
        }

        let store = PersistenceStore.shared
        let sorted = merged.values.sorted { a, b in
            let aTrusted = store.trustedDevice(for: a.deviceId) != nil
            let bTrusted = store.trustedDevice(for: b.deviceId) != nil
            if aTrusted != bTrusted { return aTrusted }
            return a.deviceName.localizedCaseInsensitiveCompare(b.deviceName) == .orderedAscending
        }

        // Check online transitions for trusted devices
        let currentOnlineTrusted = Set(sorted.compactMap { peer -> String? in
            store.trustedDevice(for: peer.deviceId) != nil ? peer.deviceId : nil
        })
        let newlyOnline = currentOnlineTrusted.subtracting(previouslyOnlineTrustedIds)
        for id in newlyOnline {
            if let dev = store.trustedDevice(for: id),
               let peer = merged[id],
               (store.settings.notifyOnDeviceOnline || dev.notifyOnOnline) {
                onTrustedDeviceCameOnline?(dev, peer)
            }
        }
        previouslyOnlineTrustedIds = currentOnlineTrusted
        self.peers = sorted
    }
}

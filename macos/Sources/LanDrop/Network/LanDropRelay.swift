import Foundation
import Network

/// Lightweight, zero-trust TCP relay server & client bridge for bypassing Wi-Fi AP client isolation.
/// End-to-end TLS 1.3 + certificate fingerprint pinning runs directly between sender and receiver;
/// the relay only splices encrypted ciphertext bytes and strictly restricts forwarding to private LAN IPv4 hosts.
final class LanDropRelayServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.landrop.relay.server", qos: .userInitiated)
    private let lock = NSLock()
    private var activePairs: [UUID: (NWConnection, NWConnection)] = [:]
    private var relayedBytesTotal: Int64 = 0
    private var configuredToken: String = ""

    var onStateChanged: ((Bool, String?) -> Void)?
    var onStatsChanged: ((Int, Int64) -> Void)?

    private(set) var isRunning = false
    private(set) var currentPort: Int = 53319

    func start(port: Int, token: String) {
        stop()
        currentPort = port
        lock.lock()
        configuredToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        relayedBytesTotal = 0
        lock.unlock()

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            onStateChanged?(false, "中继端口无效：\(port)")
            return
        }

        do {
            let listener = try NWListener(using: params, on: nwPort)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    self.onStateChanged?(true, nil)
                case .failed(let err):
                    self.isRunning = false
                    self.onStateChanged?(false, err.localizedDescription)
                case .cancelled:
                    self.isRunning = false
                    self.onStateChanged?(false, nil)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleClient(conn)
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            self.isRunning = false
            self.onStateChanged?(false, error.localizedDescription)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false

        lock.lock()
        let pairs = Array(activePairs.values)
        activePairs.removeAll()
        let bytes = relayedBytesTotal
        lock.unlock()

        for (a, b) in pairs {
            a.cancel()
            b.cancel()
        }
        onStatsChanged?(0, bytes)
        onStateChanged?(false, nil)
    }

    private func handleClient(_ clientConn: NWConnection) {
        clientConn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                RelayWireIO.readLine(from: clientConn, maxLength: 512, queue: self.queue, timeoutSeconds: 5.0) { result in
                    switch result {
                    case .success(let line):
                        self.processHeader(line, clientConn: clientConn)
                    case .failure:
                        clientConn.cancel()
                    }
                }
            case .failed, .cancelled:
                clientConn.cancel()
            default:
                break
            }
        }
        clientConn.start(queue: queue)
    }

    private func processHeader(_ line: String, clientConn: NWConnection) {
        let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", omittingEmptySubsequences: true)
            .map(String.init)
        guard parts.count >= 2, parts[0] == "LANDROP-RELAY-V1" else {
            sendAndClose(clientConn, "ERR INVALID_PROTOCOL\n")
            return
        }

        lock.lock()
        let expectedToken = configuredToken
        lock.unlock()

        let op = parts[1].uppercased()
        if op == "PING" {
            let supplied = parts.count >= 3 ? parts[2] : ""
            if !expectedToken.isEmpty && supplied != expectedToken {
                sendAndClose(clientConn, "ERR UNAUTHORIZED\n")
                return
            }
            sendAndClose(clientConn, "OK PONG\n")
            return
        }

        guard op == "CONNECT", parts.count >= 4 else {
            sendAndClose(clientConn, "ERR BAD_COMMAND\n")
            return
        }

        let targetHost = parts[2]
        guard let targetPort = Int(parts[3]), targetPort >= 1024, targetPort <= 65535 else {
            sendAndClose(clientConn, "ERR INVALID_PORT\n")
            return
        }
        let suppliedToken = parts.count >= 5 ? parts[4] : ""
        if !expectedToken.isEmpty && suppliedToken != expectedToken {
            sendAndClose(clientConn, "ERR UNAUTHORIZED\n")
            return
        }
        guard NetworkInfo.isPrivateLanIPv4(targetHost) else {
            sendAndClose(clientConn, "ERR TARGET_NOT_PRIVATE_LAN\n")
            return
        }

        Task {
            let bypassTun = await MainActor.run { PersistenceStore.shared.settings.bypassTunForLan }
            self.dialTargetAndSplice(
                clientConn: clientConn,
                targetHost: targetHost,
                targetPort: targetPort,
                bypassTun: bypassTun
            )
        }
    }

    private func dialTargetAndSplice(
        clientConn: NWConnection,
        targetHost: String,
        targetPort: Int,
        bypassTun: Bool
    ) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 4
        let params = NWParameters(tls: nil, tcp: tcp)
        if bypassTun && NetworkInfo.isPrivateLanIPv4(targetHost),
           let phys = PhysicalInterfaceTracker.shared.preferredPhysicalInterface(for: targetHost) {
            params.requiredInterface = phys
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(targetPort)) else {
            sendAndClose(clientConn, "ERR INVALID_PORT\n")
            return
        }

        let targetConn = NWConnection(to: .hostPort(host: NWEndpoint.Host(targetHost), port: nwPort), using: params)
        let settled = ThreadSafeBox(false)

        targetConn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if settled.getAndSet(true) { return }
                let okData = Data("OK\n".utf8)
                clientConn.send(content: okData, completion: .contentProcessed { err in
                    if err != nil {
                        clientConn.cancel()
                        targetConn.cancel()
                        return
                    }
                    self.startSplice(clientConn: clientConn, targetConn: targetConn)
                })
            case .failed(let err):
                if settled.getAndSet(true) { return }
                targetConn.cancel()
                self.sendAndClose(clientConn, "ERR TARGET_FAILED \(err.localizedDescription)\n")
            case .waiting(let err):
                if settled.getAndSet(true) { return }
                targetConn.cancel()
                self.sendAndClose(clientConn, "ERR TARGET_UNREACHABLE \(err.localizedDescription)\n")
            case .cancelled:
                if settled.getAndSet(true) { return }
                clientConn.cancel()
            default:
                break
            }
        }
        targetConn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            if settled.getAndSet(true) { return }
            targetConn.cancel()
            self?.sendAndClose(clientConn, "ERR TARGET_TIMEOUT\n")
        }
    }

    private func startSplice(clientConn: NWConnection, targetConn: NWConnection) {
        let pairId = UUID()
        lock.lock()
        activePairs[pairId] = (clientConn, targetConn)
        let activeCount = activePairs.count
        let totalBytes = relayedBytesTotal
        lock.unlock()
        onStatsChanged?(activeCount, totalBytes)

        let closed = ThreadSafeBox(false)
        let tearDown: () -> Void = { [weak self] in
            if closed.getAndSet(true) { return }
            clientConn.cancel()
            targetConn.cancel()
            guard let self else { return }
            self.lock.lock()
            self.activePairs.removeValue(forKey: pairId)
            let count = self.activePairs.count
            let bytes = self.relayedBytesTotal
            self.lock.unlock()
            self.onStatsChanged?(count, bytes)
        }

        let recordBytes: (Int64) -> Void = { [weak self] n in
            guard let self else { return }
            self.lock.lock()
            self.relayedBytesTotal += n
            let count = self.activePairs.count
            let bytes = self.relayedBytesTotal
            self.lock.unlock()
            self.onStatsChanged?(count, bytes)
        }

        RelayWireIO.pipe(from: clientConn, to: targetConn, onBytes: recordBytes, onDone: tearDown)
        RelayWireIO.pipe(from: targetConn, to: clientConn, onBytes: recordBytes, onDone: tearDown)
    }

    private func sendAndClose(_ conn: NWConnection, _ text: String) {
        conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    static func generateRandomToken(length: Int = 8) -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<length).map { _ in chars.randomElement()! })
    }
}

/// Client-side relay helpers (ping test + ephemeral 127.0.0.1 loopback bridge for full native TLS 1.3 over relay).
enum LanDropRelayClient {
    private static let queue = DispatchQueue(label: "com.landrop.relay.client", qos: .userInitiated)

    static func pingRelay(
        relayHost: String,
        relayPort: Int,
        relayToken: String,
        bypassTun: Bool,
        timeoutSeconds: Double = 3.0
    ) async throws {
        let conn = try await openRawTCP(
            host: relayHost,
            port: relayPort,
            bypassTun: bypassTun,
            timeoutSeconds: timeoutSeconds
        )
        defer { conn.cancel() }

        let tokenPart = relayToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = tokenPart.isEmpty
            ? "LANDROP-RELAY-V1 PING\n"
            : "LANDROP-RELAY-V1 PING \(tokenPart)\n"
        try await RelayWireIO.sendAll(Data(cmd.utf8), on: conn)
        let line = try await RelayWireIO.readLineAsync(from: conn, maxLength: 256, queue: queue, timeoutSeconds: timeoutSeconds)
        guard line.hasPrefix("OK") else {
            throw LanDropError.connectionFailed(parseRelayError(line))
        }
    }

    static func openTunnelBridge(
        relayHost: String,
        relayPort: Int,
        relayToken: String,
        targetHost: String,
        targetPort: Int,
        bypassTun: Bool,
        timeoutSeconds: Double = 4.0
    ) async throws -> (localPort: UInt16, closeBridge: () -> Void) {
        let relayConn = try await openRawTCP(
            host: relayHost,
            port: relayPort,
            bypassTun: bypassTun,
            timeoutSeconds: timeoutSeconds
        )

        do {
            let tokenPart = relayToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let cmd = tokenPart.isEmpty
                ? "LANDROP-RELAY-V1 CONNECT \(targetHost) \(targetPort)\n"
                : "LANDROP-RELAY-V1 CONNECT \(targetHost) \(targetPort) \(tokenPart)\n"
            try await RelayWireIO.sendAll(Data(cmd.utf8), on: relayConn)
            let resp = try await RelayWireIO.readLineAsync(from: relayConn, maxLength: 256, queue: queue, timeoutSeconds: timeoutSeconds)
            guard resp.hasPrefix("OK") else {
                relayConn.cancel()
                throw LanDropError.connectionFailed(parseRelayError(resp))
            }
        } catch {
            relayConn.cancel()
            throw error
        }

        // Ephemeral 127.0.0.1 loopback bridge so NWConnection runs native TLS 1.3 end-to-end with target peer
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let listenerParams = NWParameters(tls: nil, tcp: tcp)
        listenerParams.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        let listener = try NWListener(using: listenerParams)

        let acceptedConnBox = ThreadSafeBox<NWConnection?>(nil)
        let bridgeClosed = ThreadSafeBox(false)
        let closeBridge: () -> Void = {
            if bridgeClosed.getAndSet(true) { return }
            listener.cancel()
            acceptedConnBox.get()?.cancel()
            relayConn.cancel()
        }

        let localPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let readyDone = ThreadSafeBox(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if readyDone.getAndSet(true) { return }
                    if let p = listener.port?.rawValue {
                        cont.resume(returning: p)
                    } else {
                        closeBridge()
                        cont.resume(throwing: LanDropError.connectionFailed("无法分配本地中继桥接端口"))
                    }
                case .failed(let err):
                    if readyDone.getAndSet(true) { return }
                    closeBridge()
                    cont.resume(throwing: LanDropError.connectionFailed(err.localizedDescription))
                case .cancelled:
                    if readyDone.getAndSet(true) { return }
                    cont.resume(throwing: LanDropError.cancelled)
                default:
                    break
                }
            }

            listener.newConnectionHandler = { localConn in
                // Single-shot accept: close listener immediately once TLS client connects
                listener.cancel()
                if acceptedConnBox.get() != nil {
                    localConn.cancel()
                    return
                }
                acceptedConnBox.set(localConn)
                localConn.stateUpdateHandler = { st in
                    switch st {
                    case .ready:
                        RelayWireIO.pipe(from: localConn, to: relayConn, onBytes: { _ in }, onDone: closeBridge)
                        RelayWireIO.pipe(from: relayConn, to: localConn, onBytes: { _ in }, onDone: closeBridge)
                    case .failed, .cancelled:
                        closeBridge()
                    default:
                        break
                    }
                }
                localConn.start(queue: queue)
            }

            listener.start(queue: queue)
        }

        return (localPort, closeBridge)
    }

    private static func openRawTCP(
        host: String,
        port: Int,
        bypassTun: Bool,
        timeoutSeconds: Double
    ) async throws -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(2, Int(ceil(timeoutSeconds)))
        let params = NWParameters(tls: nil, tcp: tcp)
        if bypassTun && NetworkInfo.isPrivateLanIPv4(host),
           let phys = PhysicalInterfaceTracker.shared.preferredPhysicalInterface(for: host) {
            params.requiredInterface = phys
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw LanDropError.connectionFailed("无效中继端口 \(port)")
        }
        let conn = NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: nwPort), using: params)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let done = ThreadSafeBox(false)
            let finish: (Result<Void, Error>) -> Void = { res in
                if done.getAndSet(true) { return }
                switch res {
                case .success: cont.resume(returning: ())
                case .failure(let e):
                    conn.cancel()
                    cont.resume(throwing: e)
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(LanDropError.connectionFailed("无法连接中继节点：\(e.localizedDescription)")))
                case .waiting(let e): finish(.failure(LanDropError.connectionFailed("中继节点不可达：\(e.localizedDescription)")))
                case .cancelled: finish(.failure(LanDropError.cancelled))
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(LanDropError.connectionFailed("连接中继节点超时")))
            }
        }
        return conn
    }

    private static func parseRelayError(_ line: String) -> String {
        if line.contains("UNAUTHORIZED") { return "中继口令错误" }
        if line.contains("TARGET_NOT_PRIVATE_LAN") { return "中继仅允许转发局域网私有 IP" }
        if line.contains("TARGET_TIMEOUT") || line.contains("TARGET_UNREACHABLE") { return "中继节点无法连通目标设备" }
        return line.replacingOccurrences(of: "ERR ", with: "中继拒绝：")
    }
}

private enum RelayWireIO {
    static func sendAll(_ data: Data, on conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: LanDropError.connectionFailed(err.localizedDescription))
                } else {
                    cont.resume(returning: ())
                }
            })
        }
    }

    static func readLineAsync(
        from conn: NWConnection,
        maxLength: Int,
        queue: DispatchQueue,
        timeoutSeconds: Double
    ) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            readLine(from: conn, maxLength: maxLength, queue: queue, timeoutSeconds: timeoutSeconds) { res in
                switch res {
                case .success(let line): cont.resume(returning: line)
                case .failure(let err): cont.resume(throwing: err)
                }
            }
        }
    }

    static func readLine(
        from conn: NWConnection,
        maxLength: Int,
        queue: DispatchQueue,
        timeoutSeconds: Double,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let done = ThreadSafeBox(false)
        var buffer = Data()

        let finish: (Result<String, Error>) -> Void = { res in
            if done.getAndSet(true) { return }
            completion(res)
        }

        queue.asyncAfter(deadline: .now() + timeoutSeconds) {
            finish(.failure(LanDropError.connectionFailed("中继握手超时")))
        }

        func readNextByte() {
            if done.get() { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, isComplete, err in
                if let err {
                    finish(.failure(LanDropError.connectionFailed(err.localizedDescription)))
                    return
                }
                if let data, !data.isEmpty {
                    let byte = data[data.startIndex]
                    if byte == 0x0A { // '\n'
                        let str = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        finish(.success(str))
                        return
                    }
                    if buffer.count >= maxLength {
                        finish(.failure(LanDropError.connectionFailed("中继握手头过长")))
                        return
                    }
                    buffer.append(byte)
                    readNextByte()
                } else if isComplete {
                    finish(.failure(LanDropError.connectionFailed("中继连接已关闭")))
                } else {
                    readNextByte()
                }
            }
        }
        readNextByte()
    }

    static func pipe(
        from src: NWConnection,
        to dst: NWConnection,
        onBytes: @escaping (Int64) -> Void,
        onDone: @escaping () -> Void
    ) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                let count = Int64(data.count)
                dst.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr != nil {
                        onDone()
                    } else {
                        onBytes(count)
                        if isComplete {
                            onDone()
                        } else {
                            pipe(from: src, to: dst, onBytes: onBytes, onDone: onDone)
                        }
                    }
                })
            } else if isComplete || error != nil {
                onDone()
            } else {
                pipe(from: src, to: dst, onBytes: onBytes, onDone: onDone)
            }
        }
    }
}

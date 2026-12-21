import Foundation
import Darwin

struct UdpDiscoveredDevice {
    let deviceId: String
    let deviceName: String
    let deviceType: DeviceType
    let host: String
    let port: Int
    let fingerprint: String
}

/// Lightweight UDP LAN broadcast + multicast discovery on port 53318.
/// Complements mDNS/Bonjour and works reliably across Android ROMs where NsdManager is flaky.
final class UdpDiscoveryService {
    static let udpPort: UInt16 = 53318
    static let multicastGroup = "224.0.0.167"

    private var sockFd: Int32 = -1
    private var isRunning = false
    private let queue = DispatchQueue(label: "com.landrop.udp.discovery", qos: .utility)

    var onPeerDiscovered: ((UdpDiscoveredDevice) -> Void)?
    var getLocalAnnouncement: (() -> (deviceId: String, deviceName: String, tcpPort: Int, fingerprint: String))?

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    func sendProbeBroadcast() {
        queue.async { [weak self] in
            self?.broadcastPacket(kind: "DISCOVER")
        }
    }

    private func startOnQueue() {
        stopOnQueue()

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.udpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            return
        }

        // Join multicast group 224.0.0.167 on default interface
        var mreq = ip_mreq()
        inet_pton(AF_INET, Self.multicastGroup, &mreq.imr_multiaddr)
        mreq.imr_interface = in_addr(s_addr: INADDR_ANY)
        setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))

        // Set 1s receive timeout so stop() exits cleanly
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        self.sockFd = fd
        self.isRunning = true

        // Launch blocking receive loop on a dedicated background thread
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.receiveLoop(fd: fd)
        }

        broadcastPacket(kind: "DISCOVER")
    }

    private func stopOnQueue() {
        isRunning = false
        if sockFd >= 0 {
            Darwin.close(sockFd)
            sockFd = -1
        }
    }

    private func receiveLoop(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 2048)
        while isRunning && sockFd == fd {
            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &senderAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, 0, $0, &senderLen)
                }
            }
            if n <= 0 { continue }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var inAddr = senderAddr.sin_addr
            guard inet_ntop(AF_INET, &inAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let senderIp = String(cString: ipBuf)
            let data = Data(buf[0..<n])

            handleIncomingPacket(data: data, senderIp: senderIp, senderAddr: senderAddr, fd: fd)
        }
    }

    private func handleIncomingPacket(data: Data, senderIp: String, senderAddr: sockaddr_in, fd: Int32) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = json["type"] as? String,
              let devId = json["id"] as? String,
              let devName = json["name"] as? String,
              let tcpPort = json["port"] as? Int else {
            return
        }
        guard let local = getLocalAnnouncement?(), devId != local.deviceId else { return }

        let devType = DeviceType(rawValue: (json["deviceType"] as? String) ?? "") ?? .unknown
        let fp = (json["fp"] as? String) ?? ""
        onPeerDiscovered?(UdpDiscoveredDevice(
            deviceId: devId,
            deviceName: devName,
            deviceType: devType,
            host: senderIp,
            port: tcpPort,
            fingerprint: fp
        ))

        if kind == "DISCOVER" {
            // Reply directly via unicast UDP to the requester
            if let replyData = buildPacketData(kind: "ANNOUNCE") {
                var target = senderAddr
                target.sin_port = Self.udpPort.bigEndian
                _ = replyData.withUnsafeBytes { rawBuf in
                    withUnsafePointer(to: &target) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, rawBuf.baseAddress, replyData.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }

    private func buildPacketData(kind: String) -> Data? {
        guard let local = getLocalAnnouncement?() else { return nil }
        let dict: [String: Any] = [
            "type": kind,
            "v": 1,
            "id": local.deviceId,
            "name": local.deviceName,
            "deviceType": DeviceType.macos.rawValue,
            "port": local.tcpPort,
            "fp": local.fingerprint
        ]
        return try? JSONSerialization.data(withJSONObject: dict)
    }

    private func broadcastPacket(kind: String) {
        guard isRunning, sockFd >= 0, let data = buildPacketData(kind: kind) else { return }
        var targets: [String] = ["255.255.255.255", Self.multicastGroup]
        for bcast in Self.subnetBroadcastAddresses() where !targets.contains(bcast) {
            targets.append(bcast)
        }

        for ip in targets {
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = Self.udpPort.bigEndian
            guard inet_pton(AF_INET, ip, &target.sin_addr) == 1 else { continue }
            _ = data.withUnsafeBytes { rawBuf in
                withUnsafePointer(to: &target) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(sockFd, rawBuf.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private static func subnetBroadcastAddresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let hasBroadcast = (flags & IFF_BROADCAST) != 0

            if isUp && isRunning && !isLoopback && hasBroadcast,
               let dst = ptr.pointee.ifa_dstaddr,
               dst.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ptr.pointee.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("eth") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(dst, socklen_t(dst.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if !ip.isEmpty && !result.contains(ip) {
                            result.append(ip)
                        }
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return result
    }
}

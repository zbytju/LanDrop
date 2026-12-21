import Foundation
import Darwin
import Network

struct LocalNetworkInterface: Identifiable, Hashable {
    var id: String { "\(name):\(ip)" }
    let name: String
    let ip: String
    let isLikelyWired: Bool

    var displayLabel: String {
        if name == "en0" { return "主网卡 (\(name))" }
        if isLikelyWired { return "有线/以太网 (\(name))" }
        return "局域网 (\(name))"
    }
}

enum NetworkInfo {
    static func localIPv4Interfaces() -> [LocalNetworkInterface] {
        var result: [LocalNetworkInterface] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr = firstAddr
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && isRunning && !isLoopback, let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ptr.pointee.ifa_name)
                // Ignore bridge/utun/awdl virtual interfaces for user-facing IP display
                if name.hasPrefix("en") || name.hasPrefix("eth") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let res = getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if res == 0 {
                        let ip = String(cString: hostname)
                        if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                            let wired = name != "en0"
                            result.append(LocalNetworkInterface(name: name, ip: ip, isLikelyWired: wired))
                        }
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return result.sorted { $0.name < $1.name }
    }

    static func isPrivateLanIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        let (a, b) = (parts[0], parts[1])
        if a == 10 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        return false
    }
}

/// Tracks active physical Ethernet/Wi-Fi NWInterfaces so LanDrop can bind LAN sockets
/// directly to physical NICs, bypassing VPN/Clash TUN (utun*) split routes without touching the TUN.
final class PhysicalInterfaceTracker {
    static let shared = PhysicalInterfaceTracker()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.landrop.phys.monitor")
    private let lock = NSLock()
    private var physicalInterfaces: [NWInterface] = []

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let phys = path.availableInterfaces.filter {
                $0.type == .wiredEthernet || $0.type == .wifi
            }
            // Deduplicate by name while keeping priority order
            var seen = Set<String>()
            var unique: [NWInterface] = []
            for iface in phys where seen.insert(iface.name).inserted {
                unique.append(iface)
            }
            self?.lock.lock()
            self?.physicalInterfaces = unique
            self?.lock.unlock()
        }
        monitor.start(queue: queue)
    }

    func preferredPhysicalInterface(for targetHost: String) -> NWInterface? {
        lock.lock()
        let ifaces = physicalInterfaces
        lock.unlock()
        guard !ifaces.isEmpty else { return nil }
        if ifaces.count == 1 { return ifaces[0] }

        // If multiple physical NICs exist, prefer the one sharing the same /16 prefix as targetHost
        let targetPrefix = targetHost.split(separator: ".").prefix(2).joined(separator: ".")
        let localIPs = NetworkInfo.localIPv4Interfaces()
        if let matchedLocal = localIPs.first(where: { $0.ip.hasPrefix(targetPrefix + ".") }),
           let matchedNW = ifaces.first(where: { $0.name == matchedLocal.name }) {
            return matchedNW
        }
        // Otherwise prefer wiredEthernet, then wifi
        return ifaces.first(where: { $0.type == .wiredEthernet }) ?? ifaces.first
    }
}

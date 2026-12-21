import Foundation
import Network

enum FrameType: UInt8 {
    case json = 0x01
    case data = 0x02
}

enum LanDropError: LocalizedError {
    case connectionFailed(String)
    case unexpectedEOF
    case invalidFrame(String)
    case authenticationFailed(String)
    case fingerprintMismatch(expected: String, actual: String)
    case rejected(String)
    case checksumMismatch
    case cancelled
    case pausedBySystem

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): return "连接失败：\(msg)"
        case .unexpectedEOF: return "连接已中断"
        case .invalidFrame(let msg): return "协议帧无效：\(msg)"
        case .authenticationFailed(let msg): return "身份验证失败：\(msg)"
        case .fingerprintMismatch: return "设备证书指纹不匹配，可能存在安全风险"
        case .rejected(let msg): return msg
        case .checksumMismatch: return "文件 SHA-256 校验失败"
        case .cancelled: return "传输已取消"
        case .pausedBySystem: return "已因合盖/休眠自动暂停"
        }
    }
}

final class FramedConnection {
    let connection: NWConnection
    private let maxFrameBytes = 8 * 1024 * 1024

    init(connection: NWConnection) {
        self.connection = connection
    }

    func sendJSON<T: Encodable>(_ value: T) async throws {
        let data = try JSONEncoder().encode(value)
        try await sendFrame(type: .json, payload: data)
    }

    func sendDataChunk(_ data: Data) async throws {
        try await sendFrame(type: .data, payload: data)
    }

    func sendFrame(type: FrameType, payload: Data) async throws {
        var header = Data(capacity: 5 + payload.count)
        header.append(type.rawValue)
        var bigLen = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &bigLen) { header.append(contentsOf: $0) }
        header.append(payload)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: header, completion: .contentProcessed { error in
                if let error = error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: ())
                }
            })
        }
    }

    func readFrame() async throws -> (FrameType, Data) {
        let header = try await readExact(5)
        guard let frameType = FrameType(rawValue: header[0]) else {
            throw LanDropError.invalidFrame("未知帧类型 \(header[0])")
        }
        let length = header.subdata(in: 1..<5).withUnsafeBytes { ptr -> Int in
            Int(UInt32(bigEndian: ptr.load(as: UInt32.self)))
        }
        guard length >= 0 && length <= maxFrameBytes else {
            throw LanDropError.invalidFrame("帧长度异常：\(length)")
        }
        if length == 0 {
            return (frameType, Data())
        }
        let payload = try await readExact(length)
        return (frameType, payload)
    }

    func readJSON<T: Decodable>(_ type: T.Type) async throws -> T {
        let (frameType, payload) = try await readFrame()
        guard frameType == .json else {
            throw LanDropError.invalidFrame("期望 JSON 帧，收到二进制帧")
        }
        return try JSONDecoder().decode(T.self, from: payload)
    }

    private func readExact(_ count: Int) async throws -> Data {
        var buffer = Data(capacity: count)
        while buffer.count < count {
            let remaining = count - buffer.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, isComplete, error in
                    if let error = error {
                        cont.resume(throwing: error)
                        return
                    }
                    if let data = data, !data.isEmpty {
                        cont.resume(returning: data)
                        return
                    }
                    if isComplete {
                        cont.resume(throwing: LanDropError.unexpectedEOF)
                        return
                    }
                    cont.resume(throwing: LanDropError.unexpectedEOF)
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    func close() {
        connection.cancel()
    }
}

enum PathSanitizer {
    /// Sanitizes relative path (e.g., "Folder/sub/file.txt") preventing path traversal.
    static func sanitizeRelativePath(_ raw: String, fallbackName: String) -> [String] {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let components = normalized
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        if components.isEmpty {
            let cleanFallback = fallbackName
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "\\", with: "_")
            return [cleanFallback.isEmpty ? "unnamed_file" : cleanFallback]
        }
        return components
    }

    /// Computes a collision-free destination URL, appending " (1)", " (2)" before extension.
    static func uniqueDestinationURL(in directory: URL, relativeComponents: [String]) -> URL {
        let fm = FileManager.default
        if relativeComponents.count == 1 {
            return uniqueSingleURL(in: directory, name: relativeComponents[0])
        }
        // Preserve folder structure under directory; ensure subdirectories exist
        var current = directory
        for folder in relativeComponents.dropLast() {
            current = current.appendingPathComponent(folder, isDirectory: true)
        }
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        return uniqueSingleURL(in: current, name: relativeComponents.last!)
    }

    static func uniqueSingleURL(in directory: URL, name: String) -> URL {
        let fm = FileManager.default
        let candidate = directory.appendingPathComponent(name)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var index = 1
        while true {
            let numbered = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            let next = directory.appendingPathComponent(numbered)
            if !fm.fileExists(atPath: next.path) {
                return next
            }
            index += 1
        }
    }
}

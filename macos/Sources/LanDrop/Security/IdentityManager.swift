import Foundation
import CryptoKit
import Security
import Network

final class IdentityManager {
    static let shared = IdentityManager()

    let deviceId: String
    let certDer: Data
    let fingerprint: String // 64 lowercase hex chars
    let secIdentity: SecIdentity
    let privateKey: SecKey

    private let identityDir: URL
    private let p12Password = "landrop-local-p12"

    var shortFingerprint: String {
        let p = String(fingerprint.prefix(8)).uppercased()
        return p.count == 8 ? "\(p.prefix(4))-\(p.suffix(4))" : p
    }

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.identityDir = appSupport.appendingPathComponent("LanDrop/identity", isDirectory: true)
        try? FileManager.default.createDirectory(at: identityDir, withIntermediateDirectories: true)

        let idFile = identityDir.appendingPathComponent("device_id.txt")
        if let existing = try? String(contentsOf: idFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            self.deviceId = existing
        } else {
            let newId = UUID().uuidString.lowercased()
            try? newId.write(to: idFile, atomically: true, encoding: .utf8)
            self.deviceId = newId
        }

        let derURL = identityDir.appendingPathComponent("cert.der")
        let p12URL = identityDir.appendingPathComponent("identity.p12")

        if !FileManager.default.fileExists(atPath: derURL.path) ||
            !FileManager.default.fileExists(atPath: p12URL.path) {
            Self.generateIdentityFiles(in: identityDir, deviceId: deviceId, password: p12Password)
        }

        guard let derData = try? Data(contentsOf: derURL),
              let p12Data = try? Data(contentsOf: p12URL),
              let loaded = Self.importPKCS12(p12Data: p12Data, password: p12Password) else {
            // Regenerate once if corrupted
            Self.generateIdentityFiles(in: identityDir, deviceId: deviceId, password: p12Password)
            let derData = try! Data(contentsOf: derURL)
            let p12Data = try! Data(contentsOf: p12URL)
            let loaded = Self.importPKCS12(p12Data: p12Data, password: p12Password)!
            self.certDer = derData
            self.fingerprint = Self.sha256Hex(derData)
            self.secIdentity = loaded.identity
            self.privateKey = loaded.privateKey
            return
        }

        self.certDer = derData
        self.fingerprint = Self.sha256Hex(derData)
        self.secIdentity = loaded.identity
        self.privateKey = loaded.privateKey
    }

    private static func generateIdentityFiles(in dir: URL, deviceId: String, password: String) {
        let keyPem = dir.appendingPathComponent("key.pem")
        let certPem = dir.appendingPathComponent("cert.pem")
        let certDer = dir.appendingPathComponent("cert.der")
        let p12Path = dir.appendingPathComponent("identity.p12")

        // Use built-in macOS /usr/bin/openssl (LibreSSL) so no Homebrew dependency is needed
        let openssl = "/usr/bin/openssl"
        let run: ([String]) -> Void = { args in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: openssl)
            proc.arguments = args
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }

        // 1. Generate ECDSA P-256 private key
        run(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", keyPem.path])

        // 2. Generate 10-year self-signed X.509 certificate
        run([
            "req", "-new", "-x509",
            "-key", keyPem.path,
            "-out", certPem.path,
            "-days", "3650",
            "-sha256",
            "-subj", "/CN=LanDrop-\(deviceId.prefix(12))"
        ])

        // 3. Export DER form
        run(["x509", "-in", certPem.path, "-outform", "DER", "-out", certDer.path])

        // 4. Bundle into PKCS#12 for SecPKCS12Import
        run([
            "pkcs12", "-export",
            "-inkey", keyPem.path,
            "-in", certPem.path,
            "-out", p12Path.path,
            "-passout", "pass:\(password)"
        ])
    }

    private static func importPKCS12(p12Data: Data, password: String) -> (identity: SecIdentity, privateKey: SecKey)? {
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        if #available(macOS 15.0, *) {
            // Keep identity & private key strictly in process memory so ad-hoc rebuilds never trigger
            // blocking macOS Keychain ACL prompts inside Network.framework's serial BoringSSL queue.
            options[kSecImportToMemoryOnly as String] = true
        }
        var items: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityObj = first[kSecImportItemIdentity as String] else {
            return nil
        }
        let identity = identityObj as! SecIdentity
        var privKey: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &privKey) == errSecSuccess, let key = privKey else {
            return nil
        }
        return (identity, key)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func signHello(serverFingerprint: String, timestamp: Int64) -> String? {
        let payload = "LANDROP-V1|\(serverFingerprint.lowercased())|\(deviceId)|\(timestamp)"
        guard let data = payload.data(using: .utf8) else { return nil }
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, data as CFData, &error) as Data? else {
            return nil
        }
        return sig.base64EncodedString()
    }

    func verifyPeerHello(
        certDerBase64: String,
        peerDeviceId: String,
        timestamp: Int64,
        signatureBase64: String
    ) -> String? {
        // Check clock skew (5 minutes)
        let now = Int64(Date().timeIntervalSince1970)
        guard abs(now - timestamp) <= 300 else { return nil }
        guard let peerCertDer = Data(base64Encoded: certDerBase64),
              let sigData = Data(base64Encoded: signatureBase64),
              let secCert = SecCertificateCreateWithData(nil, peerCertDer as CFData),
              let pubKey = SecCertificateCopyKey(secCert) else {
            return nil
        }
        let payload = "LANDROP-V1|\(fingerprint.lowercased())|\(peerDeviceId)|\(timestamp)"
        guard let payloadData = payload.data(using: .utf8) else { return nil }
        var error: Unmanaged<CFError>?
        let valid = SecKeyVerifySignature(pubKey, .ecdsaSignatureMessageX962SHA256, payloadData as CFData, sigData as CFData, &error)
        guard valid else { return nil }
        return Self.sha256Hex(peerCertDer)
    }

    func makeServerTLSOptions() -> NWProtocolTLS.Options {
        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        if let secId = sec_identity_create(secIdentity) {
            sec_protocol_options_set_local_identity(secOptions, secId)
        }
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        return tlsOptions
    }

    func makeClientTLSOptions(
        expectedFingerprint: String?,
        onServerFingerprint: @escaping (String) -> Void
    ) -> NWProtocolTLS.Options {
        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        let verifyQueue = DispatchQueue(label: "com.landrop.tls.verify")
        sec_protocol_options_set_verify_block(secOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                complete(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let fp = Self.sha256Hex(der)
            onServerFingerprint(fp)
            if let expected = expectedFingerprint?.lowercased(), !expected.isEmpty {
                complete(fp == expected)
            } else {
                complete(true) // TOFU verified at protocol layer
            }
        }, verifyQueue)
        return tlsOptions
    }
}

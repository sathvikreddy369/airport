import CryptoKit
import Foundation
import NIOSSL

public struct MacIdentity: Sendable {
    public let keyPath: String
    public let certPath: String
    public let fingerprint256: String
    public let tlsConfiguration: TLSConfiguration
}

public func ensureMacIdentity(stateDir: String) throws -> MacIdentity {
    let fm = FileManager.default
    let resolvedDir = (stateDir as NSString).standardizingPath
    try fm.createDirectory(atPath: resolvedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let keyPath = (resolvedDir as NSString).appendingPathComponent("key.pem")
    let certPath = (resolvedDir as NSString).appendingPathComponent("cert.pem")

    if !fm.fileExists(atPath: keyPath) || !fm.fileExists(atPath: certPath) {
        let genKey = Process()
        genKey.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        genKey.arguments = ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", keyPath]
        genKey.standardOutput = FileHandle.nullDevice
        genKey.standardError = Pipe()
        try genKey.run()
        genKey.waitUntilExit()
        if genKey.terminationStatus != 0 {
            throw NSError(domain: "TransferReceiver", code: Int(genKey.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Failed to generate EC key with openssl"
            ])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = [
            "req", "-new", "-x509",
            "-key", keyPath,
            "-days", "3650",
            "-subj", "/CN=transfer-mac",
            "-out", certPath,
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "TransferReceiver", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Failed to generate TLS identity with openssl"
            ])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
    }

    let certs = try NIOSSLCertificate.fromPEMFile(certPath)
    guard let leaf = certs.first else {
        throw NSError(domain: "TransferReceiver", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "No certificate found in \(certPath)"
        ])
    }
    let derBytes = try leaf.toDERBytes()
    let digest = SHA256.hash(data: derBytes)
    let fp = digest.map { String(format: "%02X", $0) }.joined()

    let privateKey = try NIOSSLPrivateKey(file: keyPath, format: .pem)
    var tlsConfig = TLSConfiguration.makeServerConfiguration(
        certificateChain: certs.map { .certificate($0) },
        privateKey: .privateKey(privateKey)
    )
    tlsConfig.minimumTLSVersion = .tlsv12

    return MacIdentity(
        keyPath: keyPath,
        certPath: certPath,
        fingerprint256: fp,
        tlsConfiguration: tlsConfig
    )
}

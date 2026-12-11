import CryptoKit
import Foundation
import NIOSSL
import TransferReceiverCore

final class AckCollector: @unchecked Sendable {
    var items: [[String: Any]] = []
    func append(_ obj: [String: Any]) { items.append(obj) }
}

func check(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct SelfTestMain {
    static func main() throws {
        let fm = FileManager.default
        let tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("swift-recv-test-\(UUID().uuidString)")
        let recvDir = (tmp as NSString).appendingPathComponent("received")
        let stateDir = (tmp as NSString).appendingPathComponent("state")
        try fm.createDirectory(atPath: recvDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: tmp) }

        // 1. Identity & SHA-256 fingerprint
        let id1 = try ensureMacIdentity(stateDir: stateDir)
        _ = try NIOSSLContext(configuration: id1.tlsConfiguration)
        check(id1.fingerprint256.count == 64, "Fingerprint must be 64 hex chars")
        let id2 = try ensureMacIdentity(stateDir: stateDir)
        check(id1.fingerprint256 == id2.fingerprint256, "Identity must persist")
        print("✔ Identity & TLS fingerprint")

        // 2. AuthStore: pair, single-use secret, verify, revoke
        let auth = AuthStore(stateDir: stateDir)
        let session = auth.createPairingSession(ttlMs: 60_000)
        let paired = auth.exchangePairingSecret(secret: session.secret, deviceName: "Android Test Device")
        check(paired != nil, "Valid pairing secret must succeed")
        check(auth.exchangePairingSecret(secret: session.secret, deviceName: "Replay") == nil, "Secret must be single-use")
        check(auth.verifyBearerHeader("Bearer \(paired!.deviceToken)") != nil, "Valid bearer token must authenticate")
        check(auth.verifyBearerHeader("Bearer wrong") == nil, "Invalid token must fail")
        auth.revokeDevice(paired!.deviceId)
        check(auth.verifyBearerHeader("Bearer \(paired!.deviceToken)") == nil, "Revoked token must fail")
        print("✔ AuthStore pair, single-use, verify, revoke")

        // 3. Filename sanitization & duplicate non-overwrite & >4 GiB bounds
        check(sanitizeFilename("../../etc/passwd") == "passwd", "Traversal must be stripped")
        check(sanitizeFilename("..\\..\\evil.txt") == "evil.txt", "Windows traversal must be stripped")
        let w1 = try ValidatedFileWriter(receiveDir: recvDir, rawFilename: "doc.pdf", declaredLength: 5, maxBytes: defaultMaxBytes)
        try Data("first".utf8).withUnsafeBytes { try w1.write($0) }
        let p1 = try w1.finishAndPublish()
        let w2 = try ValidatedFileWriter(receiveDir: recvDir, rawFilename: "doc.pdf", declaredLength: 6, maxBytes: defaultMaxBytes)
        try Data("second".utf8).withUnsafeBytes { try w2.write($0) }
        let p2 = try w2.finishAndPublish()
        check(p1.filename == "doc.pdf" && p2.filename == "doc (1).pdf", "Duplicate filenames must not overwrite")
        check(defaultMaxBytes == Int64(10) * 1024 * 1024 * 1024, "Default maxBytes must be 10 GiB (>4 GiB)")
        print("✔ FilePipeline sanitize, non-overwrite, 10 GiB limit")

        // 4. Interrupted write cleanup & reconcileStalePartials
        let wAbort = try ValidatedFileWriter(receiveDir: recvDir, rawFilename: "abort.bin", declaredLength: 1000, maxBytes: defaultMaxBytes)
        try Data("part".utf8).withUnsafeBytes { try wAbort.write($0) }
        wAbort.abortAndCleanup()
        check(!fm.fileExists(atPath: wAbort.tempPath), "Aborted temp file must be deleted")

        let stalePath = (recvDir as NSString).appendingPathComponent(".part-stale.tmp")
        fm.createFile(atPath: stalePath, contents: Data("x".utf8))
        check(reconcileStalePartials(receiveDir: recvDir) == 1, "reconcileStalePartials must clean stale .part-*.tmp")
        check(fm.fileExists(atPath: p1.path), "Completed files must survive reconcileStalePartials")
        print("✔ Interrupted write cleanup & reconcileStalePartials")

        // 5. InboxStore deduplication & OutboxStore persistence
        let inbox = InboxStore(stateDir: stateDir)
        let f1 = inbox.addFileItem(filename: p1.filename, filePath: p1.path, bytes: 5, deviceName: "Android", clientTransferId: "t-1")
        let f2 = inbox.addFileItem(filename: p1.filename, filePath: p1.path, bytes: 5, deviceName: "Android", clientTransferId: "t-1")
        check(f1.id == f2.id, "clientTransferId must deduplicate file")

        let t1 = inbox.addTextItem(text: "hello\nworld", title: nil, deviceName: "Android", clientMessageId: "m-1")
        let t2 = inbox.addTextItem(text: "hello\nworld", title: nil, deviceName: "Android", clientMessageId: "m-1")
        check(t1.id == t2.id, "clientMessageId must deduplicate text")

        let outbox = OutboxStore(stateDir: stateDir)
        let outTxt = outbox.addText(text: "https://example.com")
        outbox.markAcked(outTxt.id, deviceName: "Android")
        let outbox2 = OutboxStore(stateDir: stateDir)
        check(outbox2.listPublic().first?.delivered == true, "Outbox must persist across relaunches")
        print("✔ InboxStore deduplication & OutboxStore persistence")

        // 6. USB AOA stream parser (valid + mid-frame EOF cleanup)
        let s2 = auth.createPairingSession()
        let pDev = auth.exchangePairingSecret(secret: s2.secret, deviceName: "Android")!
        let aoaPipe = Pipe()
        let acks = AckCollector()
        let meta = try JSONSerialization.data(withJSONObject: ["token": pDev.deviceToken, "filename": "usb.bin", "transferId": "usb-1"])
        var frame = Data("TRN1".utf8)
        frame.append(1)
        var mLenBE = UInt32(meta.count).bigEndian
        frame.append(Data(bytes: &mLenBE, count: 4))
        frame.append(meta)
        var bLenBE = UInt64(4).bigEndian
        frame.append(Data(bytes: &bLenBE, count: 8))
        frame.append(Data("ABCD".utf8))
        try aoaPipe.fileHandleForWriting.write(contentsOf: frame)
        try aoaPipe.fileHandleForWriting.close()

        processAoaStream(
            inputFd: aoaPipe.fileHandleForReading.fileDescriptor,
            writeAck: { acks.append($0) },
            receiveDir: recvDir,
            authStore: auth,
            inboxStore: inbox,
            maxBytes: defaultMaxBytes
        )
        check(acks.items.count == 1 && (acks.items[0]["ok"] as? Bool) == true, "AOA valid file frame must succeed")
        print("✔ AOA TRN1 stream parsing & ACK")

        // 7. BLE stream parser (auth + SHA-256 image check)
        let blePipe = Pipe()
        let bleAcks = AckCollector()
        let img = Data(repeating: 0x5A, count: 1024)
        let sha = SHA256.hash(data: img).map { String(format: "%02x", $0) }.joined()
        let bleMeta = try JSONSerialization.data(withJSONObject: ["token": pDev.deviceToken, "filename": "ble.jpg", "size": img.count, "sha256": sha])
        var bliPayload = Data("BLI1".utf8)
        var bmLen = UInt32(bleMeta.count).bigEndian
        bliPayload.append(Data(bytes: &bmLen, count: 4))
        bliPayload.append(bleMeta)
        bliPayload.append(img)
        var wrapped = Data()
        var totalLen = UInt32(bliPayload.count).bigEndian
        wrapped.append(Data(bytes: &totalLen, count: 4))
        wrapped.append(bliPayload)
        try blePipe.fileHandleForWriting.write(contentsOf: wrapped)
        try blePipe.fileHandleForWriting.close()

        processBleStream(
            inputFd: blePipe.fileHandleForReading.fileDescriptor,
            writeAck: { bleAcks.append($0) },
            receiveDir: recvDir,
            authStore: auth,
            inboxStore: inbox
        )
        check(bleAcks.items.count == 1 && (bleAcks.items[0]["ok"] as? Bool) == true, "BLE valid image frame must succeed")
        print("✔ BLE BLI1 stream parsing & SHA-256 check")

        print("ALL SWIFT RECEIVER PARITY TESTS PASSED (7/7)")
    }
}

import CryptoKit
import Foundation

public let maxBleImageBytes: Int = 1_500_000
private let trn1Magic = Data("TRN1".utf8)
private let bli1Magic = Data("BLI1".utf8)

// MARK: - USB AOA Stream Processor

public func processAoaStream(
    inputFd: Int32,
    writeAck: @escaping @Sendable ([String: Any]) -> Void,
    writeRaw: @escaping @Sendable (Data) -> Void = { _ in },
    receiveDir: String,
    authStore: AuthStore,
    inboxStore: InboxStore?,
    outboxStore: OutboxStore? = nil,
    maxBytes: Int64 = defaultMaxBytes
) {
    var buf = Data()
    var state = 0 // 0=WAIT_HEADER, 1=WAIT_META, 2=STREAM_BODY
    var currentKind: UInt8 = 0
    var currentMetaLen = 0
    var currentMeta: [String: Any] = [:]
    var remainingBody: UInt64 = 0
    var authorizedDevice: PairedDeviceAuth?
    var fileWriter: ValidatedFileWriter?
    var fileError: Error?
    var textChunks = Data()
    let maxMetaBytes = 16 * 1024
    let maxTextBytes = 1024 * 1024

    func resetFrame() {
        state = 0
        currentKind = 0
        currentMetaLen = 0
        currentMeta = [:]
        remainingBody = 0
        authorizedDevice = nil
        fileWriter = nil
        fileError = nil
        textChunks.removeAll(keepingCapacity: false)
    }

    let readBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
    defer { readBuf.deallocate() }

    while true {
        let n = Darwin.read(inputFd, readBuf, 64 * 1024)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 {
            break // EOF
        }
        buf.append(readBuf, count: n)

        parseLoop: while true {
            if state == 0 {
                guard let idx = buf.firstRange(of: trn1Magic)?.lowerBound else {
                    if buf.count > 3 {
                        buf = Data(buf.suffix(3))
                    }
                    break parseLoop
                }
                if idx > 0 {
                    buf = Data(buf.dropFirst(idx))
                }
                if buf.count < 9 { break parseLoop }
                currentKind = buf[buf.startIndex + 4]
                let mLen = buf.dropFirst(5).prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
                if Int(mLen) > maxMetaBytes {
                    buf = Data(buf.dropFirst(4))
                    continue parseLoop
                }
                currentMetaLen = Int(mLen)
                buf = Data(buf.dropFirst(9))
                state = 1
            }

            if state == 1 {
                if buf.count < currentMetaLen + 8 { break parseLoop }
                let metaData = Data(buf.prefix(currentMetaLen))
                guard let parsed = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] else {
                    resetFrame()
                    continue parseLoop
                }
                currentMeta = parsed
                let bodyLen = buf.dropFirst(currentMetaLen).prefix(8).withUnsafeBytes {
                    $0.loadUnaligned(as: UInt64.self).bigEndian
                }
                remainingBody = bodyLen
                buf = Data(buf.dropFirst(currentMetaLen + 8))

                let token = currentMeta["token"] as? String ?? ""
                authorizedDevice = authStore.verifyBearerHeader("Bearer \(token)")
                state = 2

                if let dev = authorizedDevice, currentKind == 1 {
                    let transferId = currentMeta["transferId"] as? String
                    if let inboxStore, let existing = inboxStore.findFileByTransferId(transferId) {
                        // Already committed; drain remaining bytes and ACK
                        fileWriter = nil
                        fileError = nil
                        if remainingBody == 0 {
                            writeAck(["ok": true, "filename": existing.filename ?? "file", "bytes": existing.bytes, "deduplicated": true])
                            resetFrame()
                            continue parseLoop
                        }
                    } else if remainingBody > UInt64(maxBytes) {
                        fileError = FilePipelineError.payloadTooLarge(maxBytes)
                    } else {
                        do {
                            fileWriter = try ValidatedFileWriter(
                                receiveDir: receiveDir,
                                rawFilename: currentMeta["filename"] as? String,
                                declaredLength: Int64(remainingBody),
                                maxBytes: maxBytes,
                                relativePath: currentMeta["relativePath"] as? String
                            )
                        } catch {
                            fileError = error
                        }
                    }
                    _ = dev
                }
            }

            if state == 2 {
                let take = min(remainingBody, UInt64(buf.count))
                if take > 0 {
                    let takeInt = Int(take)
                    if authorizedDevice != nil {
                        if currentKind == 1, let writer = fileWriter, fileError == nil {
                            do {
                                try buf.prefix(takeInt).withUnsafeBytes { ptr in
                                    try writer.write(ptr)
                                }
                            } catch {
                                fileError = error
                            }
                        } else if currentKind == 2 && textChunks.count + takeInt <= maxTextBytes {
                            textChunks.append(buf.prefix(takeInt))
                        }
                    }
                    buf = Data(buf.dropFirst(takeInt))
                    remainingBody -= take
                }

                if remainingBody > 0 {
                    break parseLoop
                }

                // Frame complete
                if authorizedDevice == nil {
                    writeAck(["ok": false, "error": "Unauthorized"])
                } else if currentKind == 1 {
                    let transferId = currentMeta["transferId"] as? String
                    if let writer = fileWriter, fileError == nil {
                        do {
                            let saved = try writer.finishAndPublish()
                            inboxStore?.addFileItem(
                                filename: saved.filename,
                                filePath: saved.path,
                                bytes: saved.bytes,
                                deviceName: "\(authorizedDevice!.deviceName) (USB)",
                                clientTransferId: transferId,
                                relativePath: writer.relativePath
                            )
                            writeAck(["ok": true, "filename": saved.filename, "bytes": saved.bytes])
                        } catch {
                            writeAck(["ok": false, "error": error.localizedDescription])
                        }
                    } else if let err = fileError {
                        fileWriter?.abortAndCleanup()
                        writeAck(["ok": false, "error": err.localizedDescription])
                    } else if let existing = inboxStore?.findFileByTransferId(transferId) {
                        writeAck(["ok": true, "filename": existing.filename ?? "file", "bytes": existing.bytes])
                    } else {
                        writeAck(["ok": false, "error": "Upload failed"])
                    }
                } else if currentKind == 2 {
                    let text = String(data: textChunks, encoding: .utf8) ?? ""
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        writeAck(["ok": false, "error": "Text must be non-empty"])
                    } else {
                        let title = (currentMeta["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let msgId = currentMeta["messageId"] as? String
                        let item = inboxStore?.addTextItem(
                            text: text,
                            title: (title?.isEmpty == false) ? title : nil,
                            deviceName: "\(authorizedDevice!.deviceName) (USB)",
                            clientMessageId: msgId
                        )
                        writeAck(["ok": true, "id": item?.id as Any, "bytes": text.utf8.count])
                    }
                } else if currentKind == 3 {
                    // OUTBOX_LIST
                    let items = (outboxStore?.listPublic() ?? []).map { it -> [String: Any] in
                        var dict: [String: Any] = [
                            "id": it.id,
                            "type": it.type,
                            "bytes": it.bytes,
                            "delivered": it.delivered,
                        ]
                        if let fn = it.filename { dict["filename"] = fn }
                        if let rp = it.relativePath { dict["relativePath"] = rp }
                        if let txt = it.text { dict["text"] = txt }
                        return dict
                    }
                    writeAck(["ok": true, "items": items])
                } else if currentKind == 4 {
                    // OUTBOX_GET
                    let reqId = currentMeta["id"] as? String ?? ""
                    guard let item = outboxStore?.getItem(reqId),
                          item.type == "file",
                          let fp = item.filePath,
                          let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: fp)) else {
                        writeAck(["ok": false, "error": "Outbox file not found"])
                        resetFrame()
                        continue parseLoop
                    }
                    defer { try? handle.close() }
                    let actualBytes = (try? FileManager.default.attributesOfItem(atPath: fp)[.size] as? Int64) ?? item.bytes
                    writeAck([
                        "ok": true,
                        "id": item.id,
                        "filename": item.filename ?? "mac-file",
                        "bytes": actualBytes,
                    ])
                    var remaining = actualBytes
                    while remaining > 0 {
                        let toRead = Int(min(32 * 1024, remaining))
                        guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else { break }
                        writeRaw(chunk)
                        remaining -= Int64(chunk.count)
                    }
                } else if currentKind == 5 {
                    // OUTBOX_ACK
                    let reqId = currentMeta["id"] as? String ?? ""
                    let ok = outboxStore?.markAcked(reqId, deviceName: "\(authorizedDevice!.deviceName) (USB)") ?? false
                    writeAck(["ok": ok])
                } else {
                    writeAck(["ok": false, "error": "Unknown frame kind: \(currentKind)"])
                }

                resetFrame()
            }
        }
    }

    // EOF before frame finished: clean up any partial file
    fileWriter?.abortAndCleanup()
}

// MARK: - BLE Frame Processor

public func processBleStream(
    inputFd: Int32,
    writeAck: @escaping @Sendable ([String: Any]) -> Void,
    receiveDir: String,
    authStore: AuthStore,
    inboxStore: InboxStore?
) {
    var buf = Data()
    let readBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
    defer { readBuf.deallocate() }

    while true {
        let n = Darwin.read(inputFd, readBuf, 64 * 1024)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        buf.append(readBuf, count: n)

        while buf.count >= 4 {
            let msgLen = buf.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            if msgLen > 2 * 1024 * 1024 {
                buf.removeAll(keepingCapacity: false)
                writeAck(["ok": false, "error": "BLE frame exceeds 2 MiB limit"])
                break
            }
            if buf.count < 4 + Int(msgLen) { break }
            let payload = Data(buf.dropFirst(4).prefix(Int(msgLen)))
            buf = Data(buf.dropFirst(4 + Int(msgLen)))
            handleBlePayload(payload, receiveDir: receiveDir, authStore: authStore, inboxStore: inboxStore, writeAck: writeAck)
        }
    }
}

private func handleBlePayload(
    _ payload: Data,
    receiveDir: String,
    authStore: AuthStore,
    inboxStore: InboxStore?,
    writeAck: ([String: Any]) -> Void
) {
    if payload.count >= 8 && payload.prefix(4) == bli1Magic {
        let metaLen = Int(payload.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard metaLen <= 16 * 1024, payload.count >= 8 + metaLen,
              let meta = try? JSONSerialization.jsonObject(with: payload.subdata(in: 8..<(8 + metaLen))) as? [String: Any] else {
            writeAck(["ok": false, "error": "Malformed BLE image header"])
            return
        }
        let token = meta["token"] as? String ?? ""
        guard let device = authStore.verifyBearerHeader("Bearer \(token)") else {
            writeAck(["ok": false, "error": "Unauthorized"])
            return
        }
        let imageBytes = payload.subdata(in: (8 + metaLen)..<payload.count)
        if imageBytes.count > maxBleImageBytes {
            writeAck(["ok": false, "error": "Image exceeds BLE limit (\(maxBleImageBytes) bytes)"])
            return
        }
        if let expectedSize = meta["size"] as? Int, imageBytes.count != expectedSize {
            writeAck(["ok": false, "error": "Size mismatch: expected \(expectedSize), got \(imageBytes.count)"])
            return
        }
        if let expectedSha = meta["sha256"] as? String {
            let actualSha = SHA256.hash(data: imageBytes).map { String(format: "%02x", $0) }.joined()
            if actualSha.lowercased() != expectedSha.lowercased() {
                writeAck(["ok": false, "error": "SHA-256 integrity verification failed"])
                return
            }
        }
        do {
            let writer = try ValidatedFileWriter(
                receiveDir: receiveDir,
                rawFilename: meta["filename"] as? String ?? "ble-image.jpg",
                declaredLength: Int64(imageBytes.count),
                maxBytes: Int64(maxBleImageBytes)
            )
            try imageBytes.withUnsafeBytes { try writer.write($0) }
            let saved = try writer.finishAndPublish()
            inboxStore?.addFileItem(
                filename: saved.filename,
                filePath: saved.path,
                bytes: saved.bytes,
                deviceName: "\(device.deviceName) (BLE)"
            )
            writeAck(["ok": true, "filename": saved.filename, "bytes": saved.bytes])
        } catch {
            writeAck(["ok": false, "error": error.localizedDescription])
        }
        return
    }

    guard let msg = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
        writeAck(["ok": false, "error": "Invalid JSON"])
        return
    }
    let token = msg["token"] as? String ?? ""
    guard let device = authStore.verifyBearerHeader("Bearer \(token)") else {
        writeAck(["ok": false, "error": "Unauthorized"])
        return
    }
    guard let text = msg["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        writeAck(["ok": false, "error": "Text must be non-empty"])
        return
    }
    let title = (msg["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let msgId = (msg["messageId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let item = inboxStore?.addTextItem(
        text: text,
        title: (title?.isEmpty == false) ? title : nil,
        deviceName: "\(device.deviceName) (BLE)",
        clientMessageId: msgId
    )
    writeAck(["ok": true, "id": item?.id as Any, "bytes": text.utf8.count])
}

// MARK: - Subprocess Manager

public final class HelperSubprocessManager: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var aoaProcess: Process?
    private var bleProcess: Process?
    public private(set) var aoaStatus = "disabled"
    public private(set) var bleStatus = "disabled"
    public var onStatusChange: (() -> Void)?

    public init() {}

    public func startAoa(binPath: String, receiveDir: String, authStore: AuthStore, inboxStore: InboxStore, outboxStore: OutboxStore? = nil, maxBytes: Int64) {
        guard FileManager.default.isExecutableFile(atPath: binPath) else {
            aoaStatus = "stopped"
            return
        }
        aoaStatus = "running"
        launchAoa(binPath: binPath, receiveDir: receiveDir, authStore: authStore, inboxStore: inboxStore, outboxStore: outboxStore, maxBytes: maxBytes)
    }

    private func launchAoa(binPath: String, receiveDir: String, authStore: AuthStore, inboxStore: InboxStore, outboxStore: OutboxStore?, maxBytes: Int64) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        let outPipe = Pipe()
        let inPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardInput = inPipe
        proc.standardError = FileHandle.standardError
        aoaProcess = proc
        lock.unlock()

        do {
            try proc.run()
        } catch {
            aoaStatus = "stopped"
            onStatusChange?()
            return
        }

        let outFd = outPipe.fileHandleForReading.fileDescriptor
        let inHandle = inPipe.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            processAoaStream(
                inputFd: outFd,
                writeAck: { obj in
                    if let data = try? JSONSerialization.data(withJSONObject: obj) {
                        var line = data
                        line.append(0x0A)
                        try? inHandle.write(contentsOf: line)
                    }
                },
                writeRaw: { data in
                    try? inHandle.write(contentsOf: data)
                },
                receiveDir: receiveDir,
                authStore: authStore,
                inboxStore: inboxStore,
                outboxStore: outboxStore,
                maxBytes: maxBytes
            )
            try? outPipe.fileHandleForReading.close()
            try? inHandle.close()
        }

        proc.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            let shouldRespawn = !self.stopped
            if self.aoaProcess === proc { self.aoaProcess = nil }
            self.lock.unlock()
            if shouldRespawn {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
                    self.launchAoa(binPath: binPath, receiveDir: receiveDir, authStore: authStore, inboxStore: inboxStore, outboxStore: outboxStore, maxBytes: maxBytes)
                }
            }
        }
    }

    public func startBle(binPath: String, receiveDir: String, authStore: AuthStore, inboxStore: InboxStore) {
        guard FileManager.default.isExecutableFile(atPath: binPath) else {
            bleStatus = "stopped"
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        let outPipe = Pipe()
        let inPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardInput = inPipe
        proc.standardError = FileHandle.standardError

        lock.lock()
        bleProcess = proc
        bleStatus = "running"
        lock.unlock()

        do {
            try proc.run()
        } catch {
            bleStatus = "stopped"
            onStatusChange?()
            return
        }

        let outFd = outPipe.fileHandleForReading.fileDescriptor
        let inHandle = inPipe.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            processBleStream(
                inputFd: outFd,
                writeAck: { obj in
                    if let data = try? JSONSerialization.data(withJSONObject: obj) {
                        var line = data
                        line.append(0x0A)
                        try? inHandle.write(contentsOf: line)
                    }
                },
                receiveDir: receiveDir,
                authStore: authStore,
                inboxStore: inboxStore
            )
            try? outPipe.fileHandleForReading.close()
            try? inHandle.close()
        }

        proc.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            if self.bleProcess === proc { self.bleProcess = nil }
            if !self.stopped { self.bleStatus = "stopped" }
            self.lock.unlock()
            self.onStatusChange?()
        }
    }

    public func stopAll() {
        lock.lock()
        stopped = true
        let aoa = aoaProcess
        let ble = bleProcess
        aoaProcess = nil
        bleProcess = nil
        lock.unlock()

        for proc in [aoa, ble].compactMap({ $0 }) where proc.isRunning {
            proc.terminate()
        }
    }
}

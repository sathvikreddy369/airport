import Atomics
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import NIOCore
import NIOSSL

// MARK: - Helpers

public struct LanInterfaceInfo: Codable, Sendable {
    public let name: String
    public let address: String
}

public func getLanIPv4Addresses() -> [LanInterfaceInfo] {
    var result: [LanInterfaceInfo] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
    defer { freeifaddrs(ifaddr) }

    for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
        let iface = ptr.pointee
        guard let addr = iface.ifa_addr else { continue }
        if addr.pointee.sa_family == UInt8(AF_INET) {
            let flags = Int32(iface.ifa_flags)
            if (flags & IFF_LOOPBACK) != 0 || (flags & IFF_UP) == 0 { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                let name = String(cString: iface.ifa_name)
                result.append(LanInterfaceInfo(name: name, address: ip))
            }
        }
    }
    return result
}

private func jsonResponse(_ status: HTTPResponse.Status, _ object: [String: Any]) -> Response {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return Response(
        status: status,
        headers: [
            .contentType: "application/json; charset=utf-8",
            .cacheControl: "no-store",
            HTTPField.Name("X-Content-Type-Options")!: "nosniff",
        ],
        body: .init(byteBuffer: ByteBuffer(data: data))
    )
}

private func encodableResponse<T: Encodable>(_ status: HTTPResponse.Status, _ value: T) -> Response {
    let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
    return Response(
        status: status,
        headers: [
            .contentType: "application/json; charset=utf-8",
            .cacheControl: "no-store",
            HTTPField.Name("X-Content-Type-Options")!: "nosniff",
        ],
        body: .init(byteBuffer: ByteBuffer(data: data))
    )
}

private func readBoundedJson(_ request: Request, maxBytes: Int) async throws -> [String: Any] {
    var data = Data()
    for try await chunk in request.body {
        if data.count + chunk.readableBytes > maxBytes {
            throw FilePipelineError.payloadTooLarge(Int64(maxBytes))
        }
        data.append(contentsOf: chunk.readableBytesView)
    }
    if data.isEmpty { return [:] }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw FilePipelineError.incompleteUpload("Invalid JSON payload")
    }
    return obj
}

private func copyUniqueToDir(srcPath: String, destDir: String, filename: String) throws -> String {
    try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
    let ext = (filename as NSString).pathExtension
    let stem = ext.isEmpty ? filename : (filename as NSString).deletingPathExtension

    for attempt in 0..<10_000 {
        let candidateName: String
        if attempt == 0 {
            candidateName = filename
        } else if ext.isEmpty {
            candidateName = "\(stem) (\(attempt))"
        } else {
            candidateName = "\(stem) (\(attempt)).\(ext)"
        }
        let candidate = (destDir as NSString).appendingPathComponent(candidateName)
        if !FileManager.default.fileExists(atPath: candidate) {
            try FileManager.default.copyItem(atPath: srcPath, toPath: candidate)
            return candidate
        }
    }
    throw FilePipelineError.io("Could not allocate unique destination filename")
}

// MARK: - Shared Server State & Event Hub

public final class ReceiverHub: @unchecked Sendable {
    public let receiveDir: String
    public let authStore: AuthStore
    public let inboxStore: InboxStore
    public let outboxStore: OutboxStore
    public let settingsStore: SettingsStore
    public let identity: MacIdentity
    public let maxBytes: Int64
    public let uiToken: String
    public let helpers: HelperSubprocessManager
    public let startupNotice: String?

    private let lock = NSLock()
    private var revision: Int = 1
    private var sseContinuations: [UUID: AsyncStream<ByteBuffer>.Continuation] = [:]
    private var activePair: ActivePairPayload?
    private var failedPairTimestamps: [TimeInterval] = []
    public let activeTransfers = ManagedAtomic<Int>(0)
    public var actualHttpsPort: Int

    public func isPairRateLimited() -> Bool {
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        failedPairTimestamps = failedPairTimestamps.filter { now - $0 < 60.0 }
        return failedPairTimestamps.count >= 5
    }

    public func recordFailedPairAttempt() {
        let now = Date().timeIntervalSince1970
        lock.lock()
        failedPairTimestamps = failedPairTimestamps.filter { now - $0 < 60.0 }
        failedPairTimestamps.append(now)
        lock.unlock()
    }

    public func clearFailedPairAttempts() {
        lock.lock()
        failedPairTimestamps.removeAll()
        lock.unlock()
    }

    public struct ActivePairPayload: Codable, Sendable {
        public let uri: String
        public let expiresAt: Double
        public let host: String
        public let port: Int
    }

    public init(
        receiveDir: String,
        authStore: AuthStore,
        inboxStore: InboxStore,
        outboxStore: OutboxStore,
        settingsStore: SettingsStore,
        identity: MacIdentity,
        maxBytes: Int64,
        uiToken: String,
        helpers: HelperSubprocessManager,
        startupNotice: String?,
        httpsPort: Int
    ) {
        self.receiveDir = URL(fileURLWithPath: receiveDir).standardizedFileURL.path
        self.authStore = authStore
        self.inboxStore = inboxStore
        self.outboxStore = outboxStore
        self.settingsStore = settingsStore
        self.identity = identity
        self.maxBytes = maxBytes
        self.uiToken = uiToken
        self.helpers = helpers
        self.startupNotice = startupNotice
        self.actualHttpsPort = httpsPort

        authStore.onChange = { [weak self] in self?.bumpRevision() }
        inboxStore.onChange = { [weak self] in self?.bumpRevision() }
        outboxStore.onChange = { [weak self] in self?.bumpRevision() }
        helpers.onStatusChange = { [weak self] in self?.bumpRevision() }
    }

    public func bumpRevision() {
        lock.lock()
        revision += 1
        let rev = revision
        let listeners = Array(sseContinuations.values)
        lock.unlock()

        let buf = ByteBuffer(string: "data: \(rev)\n\n")
        for cont in listeners {
            cont.yield(buf)
        }
    }

    public func currentRevision() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    public func registerSse() -> AsyncStream<ByteBuffer> {
        let id = UUID()
        return AsyncStream { cont in
            cont.yield(ByteBuffer(string: "data: connected\n\n"))
            self.lock.lock()
            self.sseContinuations[id] = cont
            self.lock.unlock()
            cont.onTermination = { _ in
                self.lock.lock()
                self.sseContinuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    public func startPairing(preferredHost: String? = nil) -> ActivePairPayload {
        let session = authStore.createPairingSession()
        let lan = getLanIPv4Addresses()
        let host = preferredHost ?? lan.first?.address ?? "127.0.0.1"
        var comps = URLComponents()
        comps.scheme = "transfer"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(actualHttpsPort)),
            URLQueryItem(name: "fp", value: identity.fingerprint256),
            URLQueryItem(name: "secret", value: session.secret),
        ]
        let payload = ActivePairPayload(
            uri: comps.string ?? "",
            expiresAt: session.expiresAtMs,
            host: host,
            port: actualHttpsPort
        )
        lock.lock()
        activePair = payload
        lock.unlock()
        bumpRevision()
        return payload
    }

    public func getActivePair() -> ActivePairPayload? {
        lock.lock()
        defer { lock.unlock() }
        if let ap = activePair, ap.expiresAt <= Date().timeIntervalSince1970 * 1000.0 {
            activePair = nil
        }
        return activePair
    }
}

// MARK: - HTTPS Router (Android-Facing)

public func buildHttpsRouter(hub: ReceiverHub) -> Router<BasicRequestContext> {
    let router = Router()

    router.get("/health") { _, _ in
        jsonResponse(.ok, [
            "ok": true,
            "service": "transfer-mac-receiver",
            "phase": 2,
            "https": true,
            "mode": "https-paired",
            "maxBytes": hub.maxBytes,
        ])
    }

    router.post("/v1/pair") { request, _ in
        if hub.isPairRateLimited() {
            return jsonResponse(.tooManyRequests, ["ok": false, "error": "Too many failed pairing attempts. Wait 60 seconds and try again."])
        }
        do {
            let body = try await readBoundedJson(request, maxBytes: maxPairJsonBytes)
            guard let paired = hub.authStore.exchangePairingSecret(
                secret: body["secret"] as? String,
                deviceName: body["deviceName"] as? String
            ) else {
                hub.recordFailedPairAttempt()
                return jsonResponse(.unauthorized, ["ok": false, "error": "Invalid or expired pairing secret"])
            }
            hub.clearFailedPairAttempts()
            return jsonResponse(.created, [
                "ok": true,
                "deviceId": paired.deviceId,
                "deviceName": paired.deviceName,
                "deviceToken": paired.deviceToken,
            ])
        } catch let err as FilePipelineError {
            if case .payloadTooLarge = err {
                return jsonResponse(.contentTooLarge, ["ok": false, "error": err.localizedDescription])
            }
            return jsonResponse(.badRequest, ["ok": false, "error": err.localizedDescription])
        } catch {
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.post("/v1/unpair") { request, _ in
        guard let device = hub.authStore.verifyBearerHeader(request.headers[.authorization]) else {
            return jsonResponse(.unauthorized, ["ok": false, "error": "Unauthorized"])
        }
        hub.authStore.revokeDevice(device.deviceId)
        return jsonResponse(.ok, ["ok": true])
    }

    router.post("/v1/files") { request, _ in
        guard let device = hub.authStore.verifyBearerHeader(request.headers[.authorization]) else {
            return jsonResponse(.unauthorized, ["ok": false, "error": "Unauthorized: invalid or missing bearer token"])
        }

        let current = hub.activeTransfers.wrappingIncrementThenLoad(ordering: .relaxed)
        defer { hub.activeTransfers.wrappingDecrement(ordering: .relaxed) }
        if current > 4 {
            return jsonResponse(.serviceUnavailable, ["ok": false, "error": "Too many concurrent uploads; retry shortly."])
        }

        let xTransferId = request.headers[HTTPField.Name("X-Transfer-Id")!]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = hub.inboxStore.findFileByTransferId(xTransferId) {
            for try await _ in request.body {}
            return jsonResponse(.created, [
                "ok": true,
                "filename": existing.filename ?? "file",
                "bytes": existing.bytes,
                "deduplicated": true,
            ])
        }

        var declaredLength: Int64?
        if let rawLen = request.headers[.contentLength] {
            guard let parsed = Int64(rawLen), parsed >= 0 else {
                return jsonResponse(.badRequest, ["ok": false, "error": "Invalid Content-Length header"])
            }
            if parsed > hub.maxBytes {
                return jsonResponse(.contentTooLarge, [
                    "ok": false,
                    "error": "File exceeds maximum allowed size (\(hub.maxBytes) bytes)",
                    "maxBytes": hub.maxBytes,
                ])
            }
            declaredLength = parsed
        }

        let rawFilename = request.headers[HTTPField.Name("X-Filename")!]
        let rawRelativePath = request.headers[HTTPField.Name("X-Relative-Path")!]
        let writer: ValidatedFileWriter
        do {
            writer = try ValidatedFileWriter(
                receiveDir: hub.receiveDir,
                rawFilename: rawFilename,
                declaredLength: declaredLength,
                maxBytes: hub.maxBytes,
                relativePath: rawRelativePath
            )
        } catch let err as FilePipelineError {
            if case .payloadTooLarge = err {
                return jsonResponse(.contentTooLarge, ["ok": false, "error": err.localizedDescription, "maxBytes": hub.maxBytes])
            }
            return jsonResponse(.internalServerError, ["ok": false, "error": err.localizedDescription])
        } catch {
            return jsonResponse(.internalServerError, ["ok": false, "error": error.localizedDescription])
        }

        do {
            for try await chunk in request.body {
                try chunk.withUnsafeReadableBytes { ptr in
                    try writer.write(ptr)
                }
            }
            let saved = try writer.finishAndPublish()
            hub.inboxStore.addFileItem(
                filename: saved.filename,
                filePath: saved.path,
                bytes: saved.bytes,
                deviceName: device.deviceName,
                clientTransferId: xTransferId,
                relativePath: writer.relativePath
            )
            return jsonResponse(.created, [
                "ok": true,
                "filename": saved.filename,
                "bytes": saved.bytes,
            ])
        } catch let err as FilePipelineError {
            writer.abortAndCleanup()
            switch err {
            case .payloadTooLarge:
                return jsonResponse(.contentTooLarge, ["ok": false, "error": err.localizedDescription, "maxBytes": hub.maxBytes])
            case .diskFull:
                return jsonResponse(.init(code: 507, reasonPhrase: "Insufficient Storage"), ["ok": false, "error": err.localizedDescription])
            case .incompleteUpload:
                return jsonResponse(.badRequest, ["ok": false, "error": err.localizedDescription])
            case .io:
                return jsonResponse(.internalServerError, ["ok": false, "error": err.localizedDescription])
            }
        } catch {
            writer.abortAndCleanup()
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.post("/v1/text") { request, _ in
        guard let device = hub.authStore.verifyBearerHeader(request.headers[.authorization]) else {
            return jsonResponse(.unauthorized, ["ok": false, "error": "Unauthorized"])
        }
        do {
            let body = try await readBoundedJson(request, maxBytes: maxTextJsonBytes)
            guard let text = body["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return jsonResponse(.badRequest, ["ok": false, "error": "Field \"text\" must be a non-empty string"])
            }
            let rawTitle = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false) ? String(rawTitle!.prefix(120)) : nil
            let rawMsgId = (body["messageId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let msgId = (rawMsgId?.isEmpty == false) ? String(rawMsgId!.prefix(128)) : nil

            let item = hub.inboxStore.addTextItem(
                text: text,
                title: title,
                deviceName: device.deviceName,
                clientMessageId: msgId
            )
            return jsonResponse(.created, [
                "ok": true,
                "id": item.id,
                "bytes": text.utf8.count,
            ])
        } catch let err as FilePipelineError {
            if case .payloadTooLarge = err {
                return jsonResponse(.contentTooLarge, ["ok": false, "error": err.localizedDescription])
            }
            return jsonResponse(.badRequest, ["ok": false, "error": err.localizedDescription])
        } catch {
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.get("/v1/outbox") { request, _ in
        guard hub.authStore.verifyBearerHeader(request.headers[.authorization]) != nil else {
            return jsonResponse(.unauthorized, ["ok": false, "error": "Unauthorized"])
        }
        struct OutboxListResponse: Encodable {
            let ok: Bool
            let items: [PublicOutboxItem]
        }
        return encodableResponse(.ok, OutboxListResponse(ok: true, items: hub.outboxStore.listPublic()))
    }

    router.get("/v1/outbox/{id}/download") { request, context in
        guard hub.authStore.verifyBearerHeader(request.headers[.authorization]) != nil else {
            return jsonResponse(.unauthorized, ["ok": false, "error": "Unauthorized"])
        }
        let id = context.parameters.get("id") ?? ""
        guard let item = hub.outboxStore.getItem(id),
              item.type == "file",
              let filePath = item.filePath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value else {
            return jsonResponse(.notFound, ["ok": false, "error": "Outbox file not found"])
        }

        var start: Int64 = 0
        var end: Int64 = totalSize - 1
        var isRange = false

        if let rangeHeader = request.headers[.range] {
            let trimmed = rangeHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("bytes=") {
                let parts = trimmed.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                if parts.count == 2, let s = Int64(parts[0]) {
                    start = s
                    if !parts[1].isEmpty, let e = Int64(parts[1]) {
                        end = min(e, totalSize - 1)
                    }
                    isRange = true
                }
            }
            if !isRange || start < 0 || start >= totalSize || start > end {
                return Response(
                    status: .rangeNotSatisfiable,
                    headers: [.contentRange: "bytes */\(totalSize)"]
                )
            }
        }

        let contentLength = max(0, end - start + 1)
        var headers: HTTPFields = [
            .contentType: "application/octet-stream",
            .contentLength: String(contentLength),
            .acceptRanges: "bytes",
        ]
        if isRange {
            headers[.contentRange] = "bytes \(start)-\(end)/\(totalSize)"
        }

        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
        try handle.seek(toOffset: UInt64(start))

        let stream = AsyncStream<ByteBuffer> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? handle.close() }
                var remaining = contentLength
                while remaining > 0 {
                    let toRead = Int(min(64 * 1024, remaining))
                    guard let data = try? handle.read(upToCount: toRead), !data.isEmpty else {
                        break
                    }
                    continuation.yield(ByteBuffer(data: data))
                    remaining -= Int64(data.count)
                }
                continuation.finish()
            }
        }

        return Response(
            status: isRange ? .partialContent : .ok,
            headers: headers,
            body: .init(asyncSequence: stream)
        )
    }

    router.post("/v1/outbox/{id}/ack") { request, context in
        guard let device = hub.authStore.verifyBearerHeader(request.headers[.authorization]) else {
            return jsonResponse(.unauthorized, ["ok": false, "error": "Unauthorized"])
        }
        let id = context.parameters.get("id") ?? ""
        let ok = hub.outboxStore.markAcked(id, deviceName: device.deviceName)
        return jsonResponse(ok ? .ok : .notFound, ["ok": ok])
    }

    return router
}

// MARK: - Loopback UI & Control Router

private func isLoopbackHost(_ hostHeader: String?) -> Bool {
    guard let hostHeader else { return false }
    let host = hostHeader.split(separator: ":").first?.lowercased() ?? ""
    return host == "127.0.0.1" || host == "localhost"
}

private func isLoopbackOrigin(_ originHeader: String?) -> Bool {
    guard let originHeader, !originHeader.isEmpty else { return true }
    guard let url = URL(string: originHeader), let host = url.host?.lowercased() else { return false }
    return host == "127.0.0.1" || host == "localhost"
}

public func buildUiRouter(hub: ReceiverHub) -> Router<BasicRequestContext> {
    let router = Router()

    // Security middleware for loopback Host, Origin, and X-Control-Token
    router.middlewares.add(LoopbackSecurityMiddleware(uiToken: hub.uiToken))

    router.get("/events") { _, _ in
        Response(
            status: .ok,
            headers: [
                .contentType: "text/event-stream",
                .cacheControl: "no-cache",
                .connection: "keep-alive",
            ],
            body: .init(asyncSequence: hub.registerSse())
        )
    }

    router.get("/api/state") { _, _ in
        struct StatePayload: Encodable {
            let revision: Int
            let items: [InboxItemRecord]
            let outbox: [PublicOutboxItem]
            let devices: [PublicDevice]
            let settings: ReceiverSettings
            let activePair: ReceiverHub.ActivePairPayload?
            let port: Int
            let lanUrls: [LanInterfaceInfo]
            let fingerprint256: String
            let receiveDir: String
            let activeTransfers: Int
            let aoaStatus: String
            let bleStatus: String
            let startupNotice: String?
        }

        let payload = StatePayload(
            revision: hub.currentRevision(),
            items: hub.inboxStore.listItems(),
            outbox: hub.outboxStore.listPublic(),
            devices: hub.authStore.listDevices(),
            settings: hub.settingsStore.get(),
            activePair: hub.getActivePair(),
            port: hub.actualHttpsPort,
            lanUrls: getLanIPv4Addresses(),
            fingerprint256: hub.identity.fingerprint256,
            receiveDir: hub.receiveDir,
            activeTransfers: hub.activeTransfers.load(ordering: .relaxed),
            aoaStatus: hub.helpers.aoaStatus,
            bleStatus: hub.helpers.bleStatus,
            startupNotice: hub.startupNotice
        )
        return encodableResponse(.ok, payload)
    }

    router.post("/api/settings") { request, _ in
        do {
            let patch = try await readBoundedJson(request, maxBytes: 64 * 1024)
            let updated = hub.settingsStore.update(
                saveBehavior: patch["saveBehavior"] as? String,
                unsavedRetentionDays: patch["unsavedRetentionDays"] as? Int,
                deleteStagingAfterSave: patch["deleteStagingAfterSave"] as? Bool,
                autoCopyText: patch["autoCopyText"] as? Bool
            )
            hub.inboxStore.reconcileExpiredUnsaved(retentionDays: updated.unsavedRetentionDays)
            hub.bumpRevision()
            struct Resp: Encodable {
                let ok: Bool
                let settings: ReceiverSettings
            }
            return encodableResponse(.ok, Resp(ok: true, settings: updated))
        } catch {
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.post("/api/pair/start") { request, _ in
        let body = (try? await readBoundedJson(request, maxBytes: 16 * 1024)) ?? [:]
        let pair = hub.startPairing(preferredHost: body["host"] as? String)
        struct Resp: Encodable {
            let ok: Bool
            let activePair: ReceiverHub.ActivePairPayload
        }
        return encodableResponse(.ok, Resp(ok: true, activePair: pair))
    }

    router.post("/api/devices/revoke") { request, _ in
        let body = try await readBoundedJson(request, maxBytes: 16 * 1024)
        let deviceId = body["deviceId"] as? String ?? ""
        let ok = hub.authStore.revokeDevice(deviceId)
        return jsonResponse(ok ? .ok : .notFound, ["ok": ok])
    }

    router.post("/api/outbox/text") { request, _ in
        let body = try await readBoundedJson(request, maxBytes: maxTextJsonBytes)
        guard let text = body["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return jsonResponse(.badRequest, ["ok": false, "error": "Text must be non-empty"])
        }
        let item = hub.outboxStore.addText(text: text.trimmingCharacters(in: .whitespacesAndNewlines))
        return jsonResponse(.created, ["ok": true, "id": item.id])
    }

    router.post("/api/outbox/local-file") { request, _ in
        do {
            let body = try await readBoundedJson(request, maxBytes: 64 * 1024)
            guard let filePath = body["filePath"] as? String, !filePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return jsonResponse(.badRequest, ["ok": false, "error": "filePath is required"])
            }
            let resolved = URL(fileURLWithPath: filePath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else {
                return jsonResponse(.badRequest, ["ok": false, "error": "Not a regular file"])
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: resolved)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            try FileManager.default.createDirectory(atPath: hub.outboxStore.outboxFilesDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let tempPath = (hub.outboxStore.outboxFilesDir as NSString).appendingPathComponent(".tmp-\(UUID().uuidString)")
            try FileManager.default.copyItem(atPath: resolved, toPath: tempPath)
            let relPath = sanitizeRelativePath(body["relativePath"] as? String)
            let item = try hub.outboxStore.addFile(
                filename: (resolved as NSString).lastPathComponent,
                tempFilePath: tempPath,
                bytes: size,
                relativePath: relPath
            )
            return jsonResponse(.created, ["ok": true, "id": item.id, "filename": item.filename ?? "file", "bytes": size])
        } catch {
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.post("/api/outbox/remove") { request, _ in
        let body = try await readBoundedJson(request, maxBytes: 16 * 1024)
        let id = body["id"] as? String ?? ""
        let ok = hub.outboxStore.removeItem(id)
        return jsonResponse(ok ? .ok : .notFound, ["ok": ok])
    }

    router.post("/api/outbox/clear-delivered") { _, _ in
        let removed = hub.outboxStore.clearDelivered()
        return jsonResponse(.ok, ["ok": true, "removed": removed])
    }

    router.post("/api/inbox/clear-history") { _, _ in
        hub.inboxStore.clearItems()
        return jsonResponse(.ok, ["ok": true])
    }

    router.post("/api/inbox/save-to-downloads") { request, _ in
        do {
            let body = try await readBoundedJson(request, maxBytes: 16 * 1024)
            let id = body["id"] as? String ?? ""
            guard let item = hub.inboxStore.getItem(id),
                  item.type == "file",
                  let srcPath = item.path,
                  FileManager.default.fileExists(atPath: srcPath) else {
                return jsonResponse(.notFound, ["ok": false, "error": "File item not found"])
            }
            let downloadsDir = (NSHomeDirectory() as NSString).appendingPathComponent("Downloads")
            let dest = try copyUniqueToDir(srcPath: srcPath, destDir: downloadsDir, filename: item.filename ?? (srcPath as NSString).lastPathComponent)
            hub.inboxStore.markSaved(id, savedPath: dest)
            if hub.settingsStore.get().deleteStagingAfterSave && srcPath != dest {
                try? FileManager.default.removeItem(atPath: srcPath)
            }
            return jsonResponse(.ok, ["ok": true, "savedPath": dest])
        } catch {
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.post("/api/inbox/save-as") { request, _ in
        do {
            let body = try await readBoundedJson(request, maxBytes: 32 * 1024)
            let id = body["id"] as? String ?? ""
            let destPath = body["destPath"] as? String ?? ""
            guard let item = hub.inboxStore.getItem(id),
                  item.type == "file",
                  let srcPath = item.path,
                  FileManager.default.fileExists(atPath: srcPath) else {
                return jsonResponse(.notFound, ["ok": false, "error": "File item not found"])
            }
            guard !destPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return jsonResponse(.badRequest, ["ok": false, "error": "destPath is required"])
            }
            let resolvedDest = URL(fileURLWithPath: destPath).standardizedFileURL.path
            try FileManager.default.createDirectory(atPath: (resolvedDest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: resolvedDest) {
                try FileManager.default.removeItem(atPath: resolvedDest)
            }
            try FileManager.default.copyItem(atPath: srcPath, toPath: resolvedDest)
            hub.inboxStore.markSaved(id, savedPath: resolvedDest)
            if hub.settingsStore.get().deleteStagingAfterSave && srcPath != resolvedDest {
                try? FileManager.default.removeItem(atPath: srcPath)
            }
            return jsonResponse(.ok, ["ok": true, "savedPath": resolvedDest])
        } catch {
            return jsonResponse(.badRequest, ["ok": false, "error": error.localizedDescription])
        }
    }

    router.post("/api/reveal") { request, _ in
        let body = try await readBoundedJson(request, maxBytes: 16 * 1024)
        let id = body["id"] as? String ?? ""
        guard let item = hub.inboxStore.getItem(id), item.type == "file" else {
            return jsonResponse(.notFound, ["ok": false, "error": "File item not found"])
        }
        let targetPath: String
        if let saved = item.savedPath, FileManager.default.fileExists(atPath: saved) {
            targetPath = saved
        } else if let staged = item.path {
            targetPath = staged
        } else {
            return jsonResponse(.notFound, ["ok": false, "error": "File missing on disk"])
        }
        let resolvedTarget = URL(fileURLWithPath: targetPath).standardizedFileURL.path
        if item.savedPath == nil && !resolvedTarget.hasPrefix(hub.receiveDir + "/") {
            return jsonResponse(.forbidden, ["ok": false, "error": "Path outside receive directory"])
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-R", resolvedTarget]
        try? proc.run()
        return jsonResponse(.ok, ["ok": true])
    }

    return router
}

private struct LoopbackSecurityMiddleware: RouterMiddleware {
    let uiToken: String

    func handle(_ request: Request, context: BasicRequestContext, next: (Request, BasicRequestContext) async throws -> Response) async throws -> Response {
        guard isLoopbackHost(request.head.authority) else {
            return jsonResponse(.forbidden, ["ok": false, "error": "Forbidden Host header"])
        }
        if request.uri.path.hasPrefix("/api/") {
            guard isLoopbackOrigin(request.headers[.origin]) else {
                return jsonResponse(.forbidden, ["ok": false, "error": "Cross-origin request blocked"])
            }
        }
        if request.method == .post && request.uri.path.hasPrefix("/api/") {
            let provided = request.headers[HTTPField.Name("X-Control-Token")!] ?? ""
            if !uiToken.isEmpty && !timingSafeEqual(provided, uiToken) {
                return jsonResponse(.unauthorized, ["ok": false, "error": "Missing or invalid X-Control-Token"])
            }
        }
        return try await next(request, context)
    }
}

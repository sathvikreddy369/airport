import CryptoKit
import Foundation

// MARK: - Helpers

func sha256Hex(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func timingSafeEqual(_ a: String, _ b: String) -> Bool {
    let aBytes = Array(a.utf8)
    let bBytes = Array(b.utf8)
    guard aBytes.count == bBytes.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<aBytes.count {
        diff |= aBytes[i] ^ bBytes[i]
    }
    return diff == 0
}

func randomHex(byteCount: Int) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    return bytes.map { String(format: "%02x", $0) }.joined()
}

func isoNow() -> String {
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fmt.string(from: Date())
}

func atomicWriteJson<T: Encodable>(_ value: T, to path: String) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(value) else { return }
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let tmp = "\(path).\(UUID().uuidString).tmp"
    FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600])
    _ = Darwin.rename(tmp, path)
}

// MARK: - AuthStore

public struct PairedDeviceRecord: Codable, Sendable {
    public let deviceId: String
    public let deviceName: String
    public let tokenHash: String
    public let createdAt: String
}

public struct PublicDevice: Codable, Sendable {
    public let deviceId: String
    public let deviceName: String
    public let createdAt: String
}

public struct PairedDeviceAuth: Sendable {
    public let deviceId: String
    public let deviceName: String
    public let createdAt: String
}

public final class AuthStore: @unchecked Sendable {
    private let lock = NSLock()
    private let stateDir: String
    private let devicesPath: String
    private var devices: [PairedDeviceRecord]
    private var pairingSessions: [String: Double] = [:] // secretHash -> expiresAtMs
    public var onChange: (() -> Void)?

    public init(stateDir: String) {
        self.stateDir = (stateDir as NSString).standardizingPath
        self.devicesPath = (self.stateDir as NSString).appendingPathComponent("paired-devices.json")
        if let data = FileManager.default.contents(atPath: self.devicesPath),
           let decoded = try? JSONDecoder().decode([PairedDeviceRecord].self, from: data) {
            self.devices = decoded
        } else {
            self.devices = []
        }
    }

    private func pruneExpiredLocked() {
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        pairingSessions = pairingSessions.filter { $0.value > nowMs }
    }

    public func createPairingSession(ttlMs: Double = 5 * 60 * 1000) -> (secret: String, expiresAtMs: Double) {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked()
        let secret = randomHex(byteCount: 24)
        let secretHash = sha256Hex(secret)
        let expiresAt = Date().timeIntervalSince1970 * 1000.0 + ttlMs
        pairingSessions[secretHash] = expiresAt
        return (secret, expiresAt)
    }

    public func exchangePairingSecret(secret: String?, deviceName: String?) -> (deviceId: String, deviceName: String, deviceToken: String)? {
        guard let secret = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty else {
            return nil
        }
        let candidateHash = sha256Hex(secret)

        lock.lock()
        pruneExpiredLocked()
        var matchedKey: String?
        for key in pairingSessions.keys {
            if timingSafeEqual(candidateHash, key) {
                matchedKey = key
                break
            }
        }
        guard let key = matchedKey else {
            lock.unlock()
            return nil
        }
        pairingSessions.removeValue(forKey: key)

        let deviceId = UUID().uuidString.lowercased()
        let deviceToken = randomHex(byteCount: 32)
        let cleanName: String
        if let dn = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !dn.isEmpty {
            cleanName = String(dn.prefix(64))
        } else {
            cleanName = "Android Device"
        }

        devices.append(PairedDeviceRecord(
            deviceId: deviceId,
            deviceName: cleanName,
            tokenHash: sha256Hex(deviceToken),
            createdAt: isoNow()
        ))
        atomicWriteJson(devices, to: devicesPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return (deviceId, cleanName, deviceToken)
    }

    public func verifyBearerHeader(_ authHeader: String?) -> PairedDeviceAuth? {
        guard let authHeader, authHeader.hasPrefix("Bearer ") else { return nil }
        let token = authHeader.dropFirst("Bearer ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        return verifyToken(token)
    }

    public func verifyToken(_ token: String) -> PairedDeviceAuth? {
        let candidateHash = sha256Hex(token)
        lock.lock()
        defer { lock.unlock() }
        for d in devices {
            if timingSafeEqual(candidateHash, d.tokenHash) {
                return PairedDeviceAuth(deviceId: d.deviceId, deviceName: d.deviceName, createdAt: d.createdAt)
            }
        }
        return nil
    }

    @discardableResult
    public func revokeDevice(_ deviceId: String) -> Bool {
        lock.lock()
        let before = devices.count
        devices.removeAll { $0.deviceId == deviceId }
        let changed = devices.count != before
        if changed {
            atomicWriteJson(devices, to: devicesPath)
        }
        let cb = onChange
        lock.unlock()
        if changed { cb?() }
        return changed
    }

    public func listDevices() -> [PublicDevice] {
        lock.lock()
        defer { lock.unlock() }
        return devices.map { PublicDevice(deviceId: $0.deviceId, deviceName: $0.deviceName, createdAt: $0.createdAt) }
    }
}

// MARK: - InboxStore

public struct InboxItemRecord: Codable, Sendable {
    public let id: String
    public let clientTransferId: String?
    public let clientMessageId: String?
    public let type: String
    public let filename: String?
    public let relativePath: String?
    public let path: String?
    public var savedPath: String?
    public var savedAt: String?
    public let title: String?
    public let text: String?
    public let bytes: Int64
    public let deviceName: String
    public var receivedAt: String
}

public final class InboxStore: @unchecked Sendable {
    private let lock = NSLock()
    private let stateDir: String
    private let inboxPath: String
    private var items: [InboxItemRecord]
    private let maxItems = 200
    public var onChange: (() -> Void)?

    public init(stateDir: String) {
        self.stateDir = (stateDir as NSString).standardizingPath
        self.inboxPath = (self.stateDir as NSString).appendingPathComponent("inbox.json")
        if let data = FileManager.default.contents(atPath: self.inboxPath),
           let decoded = try? JSONDecoder().decode([InboxItemRecord].self, from: data) {
            self.items = decoded
        } else {
            self.items = []
        }
    }

    public func findFileByTransferId(_ clientTransferId: String?) -> InboxItemRecord? {
        guard let tid = clientTransferId, !tid.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return items.first { item in
            item.type == "file" &&
            item.clientTransferId == tid &&
            item.path != nil &&
            FileManager.default.fileExists(atPath: item.path!)
        }
    }

    @discardableResult
    public func addFileItem(filename: String, filePath: String, bytes: Int64, deviceName: String, clientTransferId: String? = nil, relativePath: String? = nil) -> InboxItemRecord {
        lock.lock()
        if let tid = clientTransferId,
           let existing = items.first(where: { $0.type == "file" && $0.clientTransferId == tid && $0.path != nil && FileManager.default.fileExists(atPath: $0.path!) }) {
            lock.unlock()
            return existing
        }
        let item = InboxItemRecord(
            id: UUID().uuidString.lowercased(),
            clientTransferId: clientTransferId,
            clientMessageId: nil,
            type: "file",
            filename: filename,
            relativePath: relativePath,
            path: URL(fileURLWithPath: filePath).standardizedFileURL.path,
            savedPath: nil,
            savedAt: nil,
            title: nil,
            text: nil,
            bytes: bytes,
            deviceName: deviceName.isEmpty ? "Android" : deviceName,
            receivedAt: isoNow()
        )
        items.insert(item, at: 0)
        if items.count > maxItems {
            items = Array(items.prefix(maxItems))
        }
        atomicWriteJson(items, to: inboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return item
    }

    @discardableResult
    public func addTextItem(text: String, title: String?, deviceName: String, clientMessageId: String? = nil) -> InboxItemRecord {
        lock.lock()
        if let mid = clientMessageId,
           let existing = items.first(where: { $0.type == "text" && $0.clientMessageId == mid }) {
            lock.unlock()
            return existing
        }
        let item = InboxItemRecord(
            id: UUID().uuidString.lowercased(),
            clientTransferId: nil,
            clientMessageId: clientMessageId,
            type: "text",
            filename: nil,
            relativePath: nil,
            path: nil,
            savedPath: nil,
            savedAt: nil,
            title: title,
            text: text,
            bytes: Int64(text.utf8.count),
            deviceName: deviceName.isEmpty ? "Android" : deviceName,
            receivedAt: isoNow()
        )
        items.insert(item, at: 0)
        if items.count > maxItems {
            items = Array(items.prefix(maxItems))
        }
        atomicWriteJson(items, to: inboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return item
    }

    public func listItems() -> [InboxItemRecord] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    public func getItem(_ id: String) -> InboxItemRecord? {
        lock.lock()
        defer { lock.unlock() }
        return items.first { $0.id == id }
    }

    @discardableResult
    public func markSaved(_ id: String, savedPath: String) -> InboxItemRecord? {
        lock.lock()
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        items[idx].savedPath = URL(fileURLWithPath: savedPath).standardizedFileURL.path
        items[idx].savedAt = isoNow()
        let updated = items[idx]
        atomicWriteJson(items, to: inboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return updated
    }

    public func clearItems() {
        lock.lock()
        items = []
        atomicWriteJson(items, to: inboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
    }

    @discardableResult
    public func reconcileExpiredUnsaved(retentionDays: Int, now: Date = Date()) -> Int {
        guard retentionDays > 0 else { return 0 }
        let maxAge = TimeInterval(retentionDays) * 24 * 60 * 60
        let iso1 = ISO8601DateFormatter()
        iso1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()

        lock.lock()
        var deleted = 0
        var changed = false
        var kept: [InboxItemRecord] = []

        for item in items {
            if item.type == "file" && item.savedPath == nil,
               let dt = iso1.date(from: item.receivedAt) ?? iso2.date(from: item.receivedAt),
               now.timeIntervalSince(dt) >= maxAge {
                if let p = item.path, FileManager.default.fileExists(atPath: p) {
                    if (try? FileManager.default.removeItem(atPath: p)) != nil {
                        deleted += 1
                    }
                }
                changed = true
                continue
            }
            kept.append(item)
        }

        if changed {
            items = kept
            atomicWriteJson(items, to: inboxPath)
        }
        let cb = onChange
        lock.unlock()
        if changed { cb?() }
        return deleted
    }
}

// MARK: - OutboxStore

public struct OutboxItemRecord: Codable, Sendable {
    public let id: String
    public let type: String
    public let filename: String?
    public let relativePath: String?
    public let filePath: String?
    public let text: String?
    public let bytes: Int64
    public let createdAt: String
    public var ackedBy: [String]
}

public struct PublicOutboxItem: Codable, Sendable {
    public let id: String
    public let type: String
    public let filename: String?
    public let relativePath: String?
    public let text: String?
    public let bytes: Int64
    public let createdAt: String
    public let delivered: Bool
}

public final class OutboxStore: @unchecked Sendable {
    private let lock = NSLock()
    private let stateDir: String
    public let outboxFilesDir: String
    private let outboxPath: String
    private var items: [OutboxItemRecord]
    public var onChange: (() -> Void)?

    public init(stateDir: String) {
        self.stateDir = (stateDir as NSString).standardizingPath
        self.outboxFilesDir = (self.stateDir as NSString).appendingPathComponent("outbox-files")
        self.outboxPath = (self.stateDir as NSString).appendingPathComponent("outbox.json")

        // Reclaim stale .tmp-* files
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: self.outboxFilesDir) {
            for name in entries where name.hasPrefix(".tmp-") {
                try? FileManager.default.removeItem(atPath: (self.outboxFilesDir as NSString).appendingPathComponent(name))
            }
        }

        if let data = FileManager.default.contents(atPath: self.outboxPath),
           let decoded = try? JSONDecoder().decode([OutboxItemRecord].self, from: data) {
            self.items = decoded.filter { item in
                if item.type == "file" {
                    return item.filePath != nil && FileManager.default.fileExists(atPath: item.filePath!)
                }
                return item.type == "text" && item.text != nil
            }
        } else {
            self.items = []
        }
    }

    @discardableResult
    public func addFile(filename: String, tempFilePath: String, bytes: Int64, relativePath: String? = nil) throws -> OutboxItemRecord {
        try FileManager.default.createDirectory(atPath: outboxFilesDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = UUID().uuidString.lowercased()
        let safeName = (filename as NSString).lastPathComponent
        let storedPath = (outboxFilesDir as NSString).appendingPathComponent("\(id)-\(safeName.isEmpty ? "file" : safeName)")
        try FileManager.default.moveItem(atPath: tempFilePath, toPath: storedPath)

        let item = OutboxItemRecord(
            id: id,
            type: "file",
            filename: safeName.isEmpty ? "file" : safeName,
            relativePath: relativePath,
            filePath: storedPath,
            text: nil,
            bytes: bytes,
            createdAt: isoNow(),
            ackedBy: []
        )
        lock.lock()
        items.insert(item, at: 0)
        atomicWriteJson(items, to: outboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return item
    }

    @discardableResult
    public func addText(text: String) -> OutboxItemRecord {
        let item = OutboxItemRecord(
            id: UUID().uuidString.lowercased(),
            type: "text",
            filename: nil,
            relativePath: nil,
            filePath: nil,
            text: text,
            bytes: Int64(text.utf8.count),
            createdAt: isoNow(),
            ackedBy: []
        )
        lock.lock()
        items.insert(item, at: 0)
        atomicWriteJson(items, to: outboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return item
    }

    public func listPublic() -> [PublicOutboxItem] {
        lock.lock()
        defer { lock.unlock() }
        return items.map {
            PublicOutboxItem(
                id: $0.id,
                type: $0.type,
                filename: $0.filename,
                relativePath: $0.relativePath,
                text: $0.text,
                bytes: $0.bytes,
                createdAt: $0.createdAt,
                delivered: !$0.ackedBy.isEmpty
            )
        }
    }

    public func getItem(_ id: String) -> OutboxItemRecord? {
        lock.lock()
        defer { lock.unlock() }
        return items.first { $0.id == id }
    }

    @discardableResult
    public func markAcked(_ id: String, deviceName: String) -> Bool {
        lock.lock()
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        if !items[idx].ackedBy.contains(deviceName) {
            items[idx].ackedBy.append(deviceName)
            atomicWriteJson(items, to: outboxPath)
        }
        let cb = onChange
        lock.unlock()
        cb?()
        return true
    }

    @discardableResult
    public func removeItem(_ id: String) -> Bool {
        lock.lock()
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        let removed = items.remove(at: idx)
        if let fp = removed.filePath {
            try? FileManager.default.removeItem(atPath: fp)
        }
        atomicWriteJson(items, to: outboxPath)
        let cb = onChange
        lock.unlock()
        cb?()
        return true
    }

    @discardableResult
    public func clearDelivered() -> Int {
        lock.lock()
        var remaining: [OutboxItemRecord] = []
        var removedCount = 0
        for item in items {
            if !item.ackedBy.isEmpty {
                if let fp = item.filePath {
                    try? FileManager.default.removeItem(atPath: fp)
                }
                removedCount += 1
            } else {
                remaining.append(item)
            }
        }
        if removedCount > 0 {
            items = remaining
            atomicWriteJson(items, to: outboxPath)
        }
        let cb = onChange
        lock.unlock()
        if removedCount > 0 { cb?() }
        return removedCount
    }
}

// MARK: - SettingsStore

public struct ReceiverSettings: Codable, Sendable, Equatable {
    public var saveBehavior: String
    public var unsavedRetentionDays: Int
    public var deleteStagingAfterSave: Bool
    public var autoCopyText: Bool

    public static let `default` = ReceiverSettings(
        saveBehavior: "ask",
        unsavedRetentionDays: 7,
        deleteStagingAfterSave: false,
        autoCopyText: true
    )
}

public final class SettingsStore: @unchecked Sendable {
    private let lock = NSLock()
    private let stateDir: String
    private let settingsPath: String
    private var settings: ReceiverSettings

    public init(stateDir: String) {
        self.stateDir = (stateDir as NSString).standardizingPath
        self.settingsPath = (self.stateDir as NSString).appendingPathComponent("settings.json")
        if let data = FileManager.default.contents(atPath: self.settingsPath),
           let decoded = try? JSONDecoder().decode(ReceiverSettings.self, from: data) {
            self.settings = Self.sanitize(decoded)
        } else {
            self.settings = .default
        }
    }

    private static func sanitize(_ s: ReceiverSettings) -> ReceiverSettings {
        let sb = ["ask", "downloads", "stage"].contains(s.saveBehavior) ? s.saveBehavior : "ask"
        let days = max(0, s.unsavedRetentionDays)
        return ReceiverSettings(
            saveBehavior: sb,
            unsavedRetentionDays: days,
            deleteStagingAfterSave: s.deleteStagingAfterSave,
            autoCopyText: s.autoCopyText
        )
    }

    public func get() -> ReceiverSettings {
        lock.lock()
        defer { lock.unlock() }
        return settings
    }

    public func update(saveBehavior: String? = nil, unsavedRetentionDays: Int? = nil, deleteStagingAfterSave: Bool? = nil, autoCopyText: Bool? = nil) -> ReceiverSettings {
        lock.lock()
        var next = settings
        if let sb = saveBehavior { next.saveBehavior = sb }
        if let d = unsavedRetentionDays { next.unsavedRetentionDays = d }
        if let ds = deleteStagingAfterSave { next.deleteStagingAfterSave = ds }
        if let ac = autoCopyText { next.autoCopyText = ac }
        settings = Self.sanitize(next)
        atomicWriteJson(settings, to: settingsPath)
        let copy = settings
        lock.unlock()
        return copy
    }
}

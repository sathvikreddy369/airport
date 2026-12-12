import Foundation

public let defaultMaxBytes: Int64 = 10 * 1024 * 1024 * 1024 // 10 GiB
public let maxTextJsonBytes: Int = 1024 * 1024 // 1 MiB
public let maxPairJsonBytes: Int = 16 * 1024 // 16 KiB

public enum FilePipelineError: Error, LocalizedError {
    case payloadTooLarge(Int64)
    case incompleteUpload(String)
    case diskFull
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge(let max):
            return "File exceeds maximum allowed size (\(max) bytes)"
        case .incompleteUpload(let msg):
            return msg
        case .diskFull:
            return "Mac disk is full (ENOSPC). Free space and retry."
        case .io(let msg):
            return msg
        }
    }
}

public func sanitizeFilename(_ rawHeader: String?) -> String {
    var decoded = ""
    if let rawHeader {
        let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        decoded = trimmed.removingPercentEncoding ?? trimmed
    }

    let cleaned = decoded
        .replacingOccurrences(of: "\\", with: "/")
        .unicodeScalars
        .filter { $0.value >= 0x20 && $0.value != 0x7f }
        .map(String.init)
        .joined()

    var base = (cleaned as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasPrefix(".") {
        base.removeFirst()
    }

    if base.isEmpty || base == "." || base == ".." {
        return "upload-\(Int(Date().timeIntervalSince1970 * 1000))"
    }

    let maxLen = 200
    if base.count > maxLen {
        let ext = (base as NSString).pathExtension
        let extWithDot = ext.isEmpty ? "" : ".\(ext)"
        let stemLimit = max(1, maxLen - extWithDot.count)
        let stem = String(base.prefix(stemLimit))
        base = "\(stem)\(extWithDot)"
    }
    return base
}

public func reconcileStalePartials(receiveDir: String) -> Int {
    let fm = FileManager.default
    let resolved = (receiveDir as NSString).standardizingPath
    guard let entries = try? fm.contentsOfDirectory(atPath: resolved) else { return 0 }
    var cleaned = 0
    for name in entries {
        if name.hasPrefix(".part-") && name.hasSuffix(".tmp") {
            let full = (resolved as NSString).appendingPathComponent(name)
            if (try? fm.removeItem(atPath: full)) != nil {
                cleaned += 1
            }
        }
    }
    return cleaned
}

public func sanitizeRelativePath(_ rawHeader: String?) -> String? {
    guard let rawHeader else { return nil }
    let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    let decoded = trimmed.removingPercentEncoding ?? trimmed
    let cleaned = decoded
        .replacingOccurrences(of: "\\", with: "/")
        .unicodeScalars
        .filter { $0.value >= 0x20 && $0.value != 0x7f }
        .map(String.init)
        .joined()
    let rawParts = cleaned.split(separator: "/").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    var safeParts: [String] = []
    for part in rawParts {
        if part.isEmpty || part == "." { continue }
        if part == ".." { return nil }
        var p = part
        while p.hasPrefix(".") { p.removeFirst() }
        if !p.isEmpty {
            safeParts.append(String(p.prefix(180)))
        }
    }
    return safeParts.isEmpty ? nil : safeParts.joined(separator: "/")
}

public func publishUniqueFile(tempPath: String, receiveDir: String, safeFilename: String, relativePath: String? = nil) throws -> (filename: String, path: String) {
    let resolvedDir = URL(fileURLWithPath: receiveDir).standardizedFileURL.path
    var targetDir = resolvedDir
    var targetFilename = safeFilename
    if let rel = sanitizeRelativePath(relativePath) {
        let comps = rel.split(separator: "/").map(String.init)
        if let last = comps.last {
            targetFilename = sanitizeFilename(last)
        }
        if comps.count > 1 {
            let subDir = comps.dropLast().joined(separator: "/")
            let subURL = URL(fileURLWithPath: resolvedDir).appendingPathComponent(subDir).standardizedFileURL
            guard subURL.path.hasPrefix(resolvedDir + "/") else {
                throw FilePipelineError.io("Resolved subfolder escaped receive directory")
            }
            try FileManager.default.createDirectory(at: subURL, withIntermediateDirectories: true)
            targetDir = subURL.path
        }
    }

    let ext = (targetFilename as NSString).pathExtension
    let stem = ext.isEmpty ? targetFilename : (targetFilename as NSString).deletingPathExtension

    for attempt in 0..<10_000 {
        let candidateName = attempt == 0 ? targetFilename : "\(stem) (\(attempt)).\(ext)"
        let finalName = ext.isEmpty && attempt > 0 ? "\(stem) (\(attempt))" : candidateName
        let candidatePath = URL(fileURLWithPath: targetDir).appendingPathComponent(finalName).standardizedFileURL.path
        guard candidatePath.hasPrefix(resolvedDir + "/") else {
            throw FilePipelineError.io("Resolved path escaped receive directory")
        }

        if Darwin.link(tempPath, candidatePath) == 0 {
            Darwin.unlink(tempPath)
            return (finalName, candidatePath)
        }
        if errno == EEXIST {
            continue
        }
        throw FilePipelineError.io(String(cString: strerror(errno)))
    }
    throw FilePipelineError.io("Could not allocate a unique filename")
}

/// Streams chunks to a `.part-<uuid>.tmp` file inside receiveDir, enforcing maxBytes (>4 GiB safe).
public final class ValidatedFileWriter {
    public let tempPath: String
    public let receiveDir: String
    public let safeFilename: String
    public let relativePath: String?
    public let maxBytes: Int64
    public let declaredLength: Int64?
    public private(set) var bytesWritten: Int64 = 0

    private let fd: Int32
    private var closed = false

    public init(receiveDir: String, rawFilename: String?, declaredLength: Int64?, maxBytes: Int64, relativePath: String? = nil) throws {
        if let declaredLength, declaredLength > maxBytes {
            throw FilePipelineError.payloadTooLarge(maxBytes)
        }
        let resolvedDir = URL(fileURLWithPath: receiveDir).standardizedFileURL.path
        try FileManager.default.createDirectory(atPath: resolvedDir, withIntermediateDirectories: true)

        self.receiveDir = resolvedDir
        self.safeFilename = sanitizeFilename(rawFilename)
        self.relativePath = sanitizeRelativePath(relativePath)
        self.declaredLength = declaredLength
        self.maxBytes = maxBytes
        self.tempPath = (resolvedDir as NSString).appendingPathComponent(".part-\(UUID().uuidString).tmp")

        let opened = Darwin.open(self.tempPath, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if opened < 0 {
            throw FilePipelineError.io(String(cString: strerror(errno)))
        }
        self.fd = opened
    }

    public func write(_ bytes: UnsafeRawBufferPointer) throws {
        guard !closed else { return }
        let count = Int64(bytes.count)
        if count == 0 { return }
        if bytesWritten + count > maxBytes {
            abortAndCleanup()
            throw FilePipelineError.payloadTooLarge(maxBytes)
        }
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                abortAndCleanup()
                if err == ENOSPC {
                    throw FilePipelineError.diskFull
                }
                throw FilePipelineError.io(String(cString: strerror(err)))
            }
            offset += n
        }
        bytesWritten += count
    }

    public func finishAndPublish() throws -> (filename: String, path: String, bytes: Int64) {
        if !closed {
            Darwin.close(fd)
            closed = true
        }
        if let declaredLength, bytesWritten != declaredLength {
            Darwin.unlink(tempPath)
            throw FilePipelineError.incompleteUpload("Content-Length mismatch: expected \(declaredLength), got \(bytesWritten)")
        }
        do {
            let published = try publishUniqueFile(tempPath: tempPath, receiveDir: receiveDir, safeFilename: safeFilename, relativePath: relativePath)
            return (published.filename, published.path, bytesWritten)
        } catch {
            Darwin.unlink(tempPath)
            throw error
        }
    }

    public func abortAndCleanup() {
        if !closed {
            Darwin.close(fd)
            closed = true
        }
        Darwin.unlink(tempPath)
    }

    deinit {
        if !closed {
            Darwin.close(fd)
            Darwin.unlink(tempPath)
        }
    }
}

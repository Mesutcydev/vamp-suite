import Foundation
import SharedModels
import os

/// Rolling, redacted JSONL ring-file event log store under `Library/Caches/Diagnostics/`
/// with a strict on-disk size cap (default 2 MB).
///
/// Every event is passed through `DiagnosticsRedactor` before being written to disk so
/// session tokens, passwords, fingerprints, and secrets are never persisted in diagnostics.
public actor PersistentEventLogStore: EventLogStoreProtocol {
    public static let defaultMaxTotalBytes: UInt64 = 2 * 1024 * 1024
    public static let defaultMemoryLimit: Int = 1_000

    private let directoryURL: URL
    private let activeFileURL: URL
    private let archiveFileURL: URL
    private let maxTotalBytes: UInt64
    private let maxSegmentBytes: UInt64
    private let memoryLimit: Int
    private let logger = Logger(subsystem: "com.remotedesktop.diagnostics", category: "PersistentEventLog")

    private var cachedItems: [EventLogItem] = []
    private var hasLoadedFromDisk = false

    public init(
        directory: URL? = nil,
        fileName: String = "events.jsonl",
        maxTotalBytes: UInt64 = PersistentEventLogStore.defaultMaxTotalBytes,
        memoryLimit: Int = PersistentEventLogStore.defaultMemoryLimit
    ) {
        let resolvedDir = directory ?? Self.defaultDiagnosticsDirectory()
        self.directoryURL = resolvedDir
        let sanitizedName = fileName.isEmpty ? "events.jsonl" : fileName
        self.activeFileURL = resolvedDir.appendingPathComponent(sanitizedName)
        let baseName = (sanitizedName as NSString).deletingPathExtension
        let ext = (sanitizedName as NSString).pathExtension
        let archiveName = ext.isEmpty ? "\(baseName).prev" : "\(baseName).prev.\(ext)"
        self.archiveFileURL = resolvedDir.appendingPathComponent(archiveName)

        let boundedTotal = max(4_096, maxTotalBytes)
        self.maxTotalBytes = boundedTotal
        self.maxSegmentBytes = max(2_048, boundedTotal / 2)
        self.memoryLimit = max(1, memoryLimit)
    }

    public static func defaultDiagnosticsDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    /// URL of the active JSONL segment file.
    public nonisolated var logFileURL: URL { activeFileURL }

    /// Combined on-disk size (bytes) of active + rotated JSONL ring segments.
    public func currentDiskUsageBytes() -> UInt64 {
        fileSize(at: activeFileURL) + fileSize(at: archiveFileURL)
    }

    // MARK: - EventLogStoreProtocol

    public func append(_ item: EventLogItem) async {
        loadFromDiskIfNeeded()

        let redacted = DiagnosticsRedactor.redact(item)
        cachedItems.append(redacted)
        if cachedItems.count > memoryLimit {
            cachedItems.removeFirst(cachedItems.count - memoryLimit)
        }

        persistLine(redacted)
    }

    public func recentItems(limit: Int) async -> [EventLogItem] {
        loadFromDiskIfNeeded()
        guard limit > 0 else { return [] }
        return Array(cachedItems.suffix(limit)).reversed()
    }

    public func removeAll() async {
        cachedItems.removeAll()
        hasLoadedFromDisk = true
        let fm = FileManager.default
        try? fm.removeItem(at: activeFileURL)
        try? fm.removeItem(at: archiveFileURL)
    }

    // MARK: - Persistence & Ring Rotation

    private func loadFromDiskIfNeeded() {
        guard !hasLoadedFromDisk else { return }
        hasLoadedFromDisk = true

        var loaded: [EventLogItem] = []
        let decoder = makeDecoder()
        for url in [archiveFileURL, activeFileURL] {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            for lineData in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                if let item = try? decoder.decode(EventLogItem.self, from: Data(lineData)) {
                    loaded.append(DiagnosticsRedactor.redact(item))
                }
            }
        }

        if loaded.count > memoryLimit {
            loaded.removeFirst(loaded.count - memoryLimit)
        }
        cachedItems = loaded
    }

    private func persistLine(_ item: EventLogItem) {
        let encoder = makeEncoder()
        guard var line = try? encoder.encode(item) else { return }
        line.append(0x0A) // '\n'

        // Bound a single pathological entry so it can never exceed the ring cap.
        guard UInt64(line.count) <= maxSegmentBytes else {
            logger.warning("Skipped persisting oversized diagnostic log line (\(line.count) bytes)")
            return
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            logger.error("Failed to create Diagnostics directory: \(error.localizedDescription)")
            return
        }

        let currentSize = fileSize(at: activeFileURL)
        if currentSize + UInt64(line.count) > maxSegmentBytes {
            rotateSegments()
        }

        if !fm.fileExists(atPath: activeFileURL.path) {
            _ = fm.createFile(
                atPath: activeFileURL.path,
                contents: line,
                attributes: [.posixPermissions: 0o600]
            )
            return
        }

        do {
            let handle = try FileHandle(forWritingTo: activeFileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            logger.error("Failed appending diagnostic event line: \(error.localizedDescription)")
        }
    }

    private func rotateSegments() {
        let fm = FileManager.default
        if fm.fileExists(atPath: archiveFileURL.path) {
            try? fm.removeItem(at: archiveFileURL)
        }
        if fm.fileExists(atPath: activeFileURL.path) {
            do {
                try fm.moveItem(at: activeFileURL, to: archiveFileURL)
            } catch {
                // If move fails, drop the overflowing active segment so disk usage stays capped.
                try? fm.removeItem(at: activeFileURL)
            }
        }
    }

    private func fileSize(at url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else {
            return 0
        }
        return number.uint64Value
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

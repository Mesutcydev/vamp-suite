import Foundation
import SharedModels

// MARK: - Shared Redaction Utility

/// Redacts sensitive material (tokens, secrets, passwords, PINs, fingerprints,
/// authorization headers, private keys) from diagnostic messages and metadata.
public enum DiagnosticsRedactor {
    private static let patterns = [
        "(?i)(token|secret|password|passcode|pin|fingerprint|sessionToken|authorization|privateKey|apiKey|credential|cookie)(\\s*[:=]\\s*)([^\\s,;\"']+)",
        "(?i)(bearer\\s+)([A-Za-z0-9._\\-]+)",
        "(?i)(key\\s*:\\s*)([A-Za-z0-9._\\-]+)"
    ]

    public static func redact(_ text: String) -> String {
        patterns.reduce(text) { partial, pattern in
            let template = pattern.contains("[:=]") ? "$1$2[REDACTED]" : "$1[REDACTED]"
            return partial.replacingOccurrences(
                of: pattern,
                with: template,
                options: .regularExpression
            )
        }
    }

    public static func redactMetadataValue(_ key: String, value: String) -> String {
        let lowercaseKey = key.lowercased()
        if lowercaseKey.contains("token")
            || lowercaseKey.contains("secret")
            || lowercaseKey.contains("password")
            || lowercaseKey.contains("passcode")
            || lowercaseKey.contains("fingerprint")
            || lowercaseKey.contains("privatekey")
            || lowercaseKey.contains("authorization")
            || lowercaseKey.contains("credential")
            || lowercaseKey.contains("cookie")
            || lowercaseKey == "pin"
        {
            return "[REDACTED]"
        }
        return redact(value)
    }

    public static func redact(_ item: EventLogItem) -> EventLogItem {
        EventLogItem(
            id: item.id,
            timestamp: item.timestamp,
            severity: item.severity,
            category: item.category,
            message: redact(item.message),
            metadata: item.metadata.reduce(into: [:]) { partialResult, pair in
                partialResult[pair.key] = redactMetadataValue(pair.key, value: pair.value)
            }
        )
    }
}

// MARK: - Event Log Export Service

public protocol EventLogExporting: Sendable {
    func export(
        items: [EventLogItem],
        destinationDirectory: URL,
        filePrefix: String
    ) throws -> URL
}

public struct EventLogExportService: EventLogExporting {
    public init() {}

    public func export(
        items: [EventLogItem],
        destinationDirectory: URL,
        filePrefix: String = "remote-desktop-event-log"
    ) throws -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let fileURL = destinationDirectory
            .appendingPathComponent("\(filePrefix)-\(timestamp)")
            .appendingPathExtension("json")

        let payload = ExportPayload(
            exportedAt: formatter.string(from: Date()),
            items: items.map { RedactedEventLogEntry(item: $0, formatter: formatter) }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }
}

private struct ExportPayload: Codable {
    var exportedAt: String
    var items: [RedactedEventLogEntry]
}

public struct RedactedEventLogEntry: Codable, Hashable, Sendable {
    public var timestamp: String
    public var severity: String
    public var category: String
    public var message: String
    public var metadata: [String: String]

    public init(item: EventLogItem, formatter: ISO8601DateFormatter) {
        self.timestamp = formatter.string(from: item.timestamp)
        self.severity = item.severity.rawValue
        self.category = item.category
        self.message = DiagnosticsRedactor.redact(item.message)
        self.metadata = item.metadata.reduce(into: [:]) { partialResult, pair in
            partialResult[pair.key] = DiagnosticsRedactor.redactMetadataValue(pair.key, value: pair.value)
        }
    }
}

// MARK: - Support Bundle Exporter

/// Redacted peer & transport context included in an exported diagnostic support bundle.
public struct SupportBundlePeerMetadata: Codable, Hashable, Sendable {
    public var peerID: String?
    public var displayName: String?
    public var role: String?
    public var appVersion: String?
    public var osVersion: String?
    public var transportMode: String?
    public var negotiatedCapabilities: [String]
    public var extra: [String: String]

    public init(
        peerID: String? = nil,
        displayName: String? = nil,
        role: String? = nil,
        appVersion: String? = nil,
        osVersion: String? = nil,
        transportMode: String? = nil,
        negotiatedCapabilities: [String] = [],
        extra: [String: String] = [:]
    ) {
        self.peerID = peerID
        self.displayName = displayName
        self.role = role
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.transportMode = transportMode
        self.negotiatedCapabilities = negotiatedCapabilities
        self.extra = extra
    }

    public func redacted() -> SupportBundlePeerMetadata {
        SupportBundlePeerMetadata(
            peerID: peerID.map(DiagnosticsRedactor.redact),
            displayName: displayName.map(DiagnosticsRedactor.redact),
            role: role.map(DiagnosticsRedactor.redact),
            appVersion: appVersion.map(DiagnosticsRedactor.redact),
            osVersion: osVersion.map(DiagnosticsRedactor.redact),
            transportMode: transportMode.map(DiagnosticsRedactor.redact),
            negotiatedCapabilities: negotiatedCapabilities.map(DiagnosticsRedactor.redact),
            extra: extra.reduce(into: [:]) { result, pair in
                result[pair.key] = DiagnosticsRedactor.redactMetadataValue(pair.key, value: pair.value)
            }
        )
    }
}

/// Top-level JSON structure produced by `SupportBundleExporter`.
public struct SupportBundlePayload: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var exportedAt: String
    public var sessionID: String?
    public var peer: SupportBundlePeerMetadata?
    public var latency: FrameLatencySnapshot?
    public var events: [RedactedEventLogEntry]

    public init(
        schemaVersion: Int = 1,
        exportedAt: String,
        sessionID: String? = nil,
        peer: SupportBundlePeerMetadata? = nil,
        latency: FrameLatencySnapshot? = nil,
        events: [RedactedEventLogEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.sessionID = sessionID
        self.peer = peer
        self.latency = latency
        self.events = events
    }
}

public protocol SupportBundleExporting: Sendable {
    func export(
        sessionID: UUID?,
        peer: SupportBundlePeerMetadata?,
        latency: FrameLatencySnapshot?,
        items: [EventLogItem],
        destinationDirectory: URL,
        filePrefix: String
    ) throws -> URL
}

/// Produces a redacted JSON diagnostic support bundle containing session ID,
/// peer/transport metadata, stage-by-stage frame latency p50/p95 metrics,
/// and redacted event log entries.
public struct SupportBundleExporter: SupportBundleExporting {
    public init() {}

    public func buildBundle(
        sessionID: UUID? = nil,
        peer: SupportBundlePeerMetadata? = nil,
        latency: FrameLatencySnapshot? = nil,
        items: [EventLogItem],
        now: Date = Date()
    ) -> SupportBundlePayload {
        let formatter = Self.makeISOFormatter()
        return SupportBundlePayload(
            schemaVersion: 1,
            exportedAt: formatter.string(from: now),
            sessionID: sessionID?.uuidString,
            peer: peer?.redacted(),
            latency: latency,
            events: items.map { RedactedEventLogEntry(item: $0, formatter: formatter) }
        )
    }

    public func encodeBundle(
        sessionID: UUID? = nil,
        peer: SupportBundlePeerMetadata? = nil,
        latency: FrameLatencySnapshot? = nil,
        items: [EventLogItem],
        now: Date = Date()
    ) throws -> Data {
        let payload = buildBundle(
            sessionID: sessionID,
            peer: peer,
            latency: latency,
            items: items,
            now: now
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    public func export(
        sessionID: UUID? = nil,
        peer: SupportBundlePeerMetadata? = nil,
        latency: FrameLatencySnapshot? = nil,
        items: [EventLogItem],
        destinationDirectory: URL,
        filePrefix: String = "vamp-support-bundle"
    ) throws -> URL {
        try FileManager.default.createDirectory(
            at: destinationDirectory,
            withIntermediateDirectories: true
        )
        let now = Date()
        let formatter = Self.makeISOFormatter()
        let timestamp = formatter.string(from: now).replacingOccurrences(of: ":", with: "-")
        let fileURL = destinationDirectory
            .appendingPathComponent("\(filePrefix)-\(timestamp)")
            .appendingPathExtension("json")

        let data = try encodeBundle(
            sessionID: sessionID,
            peer: peer,
            latency: latency,
            items: items,
            now: now
        )
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return fileURL
    }

    /// Convenience async helper pulling recent events from any `EventLogStoreProtocol`
    /// and a fresh latency snapshot from an optional `FrameLatencyTracker`.
    public func export(
        sessionID: UUID? = nil,
        peer: SupportBundlePeerMetadata? = nil,
        latencyTracker: FrameLatencyTracker? = nil,
        eventLogStore: any EventLogStoreProtocol,
        eventLimit: Int = 500,
        destinationDirectory: URL,
        filePrefix: String = "vamp-support-bundle"
    ) async throws -> URL {
        let items = await eventLogStore.recentItems(limit: eventLimit)
        let latencySnapshot = latencyTracker?.snapshot()
        return try export(
            sessionID: sessionID,
            peer: peer,
            latency: latencySnapshot,
            items: items,
            destinationDirectory: destinationDirectory,
            filePrefix: filePrefix
        )
    }

    private static func makeISOFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

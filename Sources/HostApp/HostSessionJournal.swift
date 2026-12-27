import Foundation
import os

/// Bounded, per-session journal of SEMANTIC session events (step C of the
/// persistent-session architecture).
///
/// Every event gets a monotonically increasing sequence number. A client that
/// reconnects asks for `events(after: lastAppliedSequence)` and applies the
/// delta — no task-plan mutation, agent status change, or user prompt is ever
/// lost just because the phone was away.
///
/// Deliberate scope boundary: this journal records SEMANTIC state only
/// (task-plan events, provider semantic events, agent prompts, terminal
/// lifecycle). Raw terminal bytes are NOT journaled — they stay in the
/// bounded in-memory reattach buffer in `HostTerminalService`. Terminal
/// scrollback is presentation state, not task state, and persisting raw
/// shell output to disk would be a pointless privacy/storage cost.
///
/// Storage: one JSON-lines file per session under `rootURL`. Writes are
/// append-only; when a file exceeds the byte budget the journal rewrites it
/// keeping the newest `maxEvents` entries.
final class HostSessionJournal: @unchecked Sendable {

    // MARK: - Event model

    enum EventType: String, Codable, Sendable {
        case terminalOpened
        case terminalClosed
        case sessionDetached
        case sessionAttached
        case taskPlan
        case providerSemantic
        case agentPrompt
    }

    struct Event: Codable, Equatable, Sendable {
        var sequence: UInt64
        var timestamp: Date
        var type: EventType
        /// The original wire message (task-plan event, provider semantic
        /// event, …) encoded as JSON. Replay decodes it with the same Codable
        /// type the live path uses, so journal and live delivery can never
        /// drift apart.
        var payload: Data
    }

    struct EventsPage: Equatable, Sendable {
        var events: [Event]
        var hasMore: Bool
        var nextSequence: UInt64
    }

    // MARK: - Configuration

    /// Per-session caps: keeps disk use bounded no matter how long an agent
    /// runs. 2 MB of semantic events ≈ thousands of task-plan mutations.
    private let maxFileBytes = 2 * 1024 * 1024
    private let maxEventsOnCompact = 400
    private let flushInterval: TimeInterval = 2.0
    private let retiredSequencesFileName = "retired_sequences.json"
    private let maxRetiredSequences = 4096

    // MARK: - State

    private let rootURL: URL
    private let queue = DispatchQueue(label: "host.session.journal")
    private var sequences: [UUID: UInt64] = [:]
    /// Highest sequence of a session whose journal was removed. A chat-only session can outlive its
    /// terminals, and restarting at 1 would make the client drop every later event as already seen.
    private var retiredSequences: [UUID: UInt64] = [:]
    private var pending: [UUID: [Event]] = [:]
    private var flushTimers: [UUID: DispatchSourceTimer] = [:]
    private let logger = Logger(subsystem: "com.remotedesktop.host", category: "SessionJournal")

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    /// Loads the highest sequence number per session so numbering continues
    /// across host restarts instead of restarting at 1 (which would make a
    /// client's `lastAppliedSequence` ambiguous).
    func load() {
        queue.sync {
            do {
                try Self.ensurePrivateDirectory(at: rootURL)
                loadRetiredSequencesLocked()
                let files = try FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "jsonl" }
                for file in files {
                    Self.applyPrivateFilePermissions(at: file)
                    guard let sessionID = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                          let lastLine = Self.lastLine(of: file),
                          let event = try? JSONDecoder.journal().decode(Event.self, from: lastLine) else { continue }
                    sequences[sessionID] = max(sequences[sessionID] ?? 0, event.sequence)
                }
            } catch {
                logger.error("Failed to load journal: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Append

    /// Appends an event and returns its sequence number.
    @discardableResult
    func append(sessionID: UUID, type: EventType, payload: Data) -> UInt64 {
        queue.sync {
            let sequence = max(sequences[sessionID] ?? 0, retiredSequences[sessionID] ?? 0) + 1
            sequences[sessionID] = sequence
            let event = Event(
                sequence: sequence,
                timestamp: Date(),
                type: type,
                payload: payload
            )
            pending[sessionID, default: []].append(event)
            scheduleFlushLocked(sessionID)
            return sequence
        }
    }

    // MARK: - Replay

    /// Events strictly after `afterSequence`, oldest first, capped at `limit`.
    func events(sessionID: UUID, after afterSequence: UInt64, limit: Int = 500) -> [Event] {
        eventsPage(sessionID: sessionID, after: afterSequence, limit: limit).events
    }

    /// Paginated events strictly after `afterSequence`, oldest first, with truncation
    /// flag and cursor so reconnecting clients never silently skip missed deltas.
    func eventsPage(sessionID: UUID, after afterSequence: UInt64, limit: Int = 500) -> EventsPage {
        queue.sync {
            flushLocked(sessionID)
            let boundedLimit = max(0, limit)
            let filtered = readAllLocked(sessionID).filter { $0.sequence > afterSequence }
            let slice = Array(filtered.prefix(boundedLimit))
            let hasMore = filtered.count > slice.count
            let nextSeq = slice.last?.sequence ?? afterSequence
            return EventsPage(events: slice, hasMore: hasMore, nextSequence: nextSeq)
        }
    }

    func lastSequence(sessionID: UUID) -> UInt64 {
        queue.sync {
            flushLocked(sessionID)
            return sequences[sessionID] ?? 0
        }
    }

    /// Flushes pending events to disk (tests, graceful host shutdown).
    func flush(sessionID: UUID) {
        queue.sync { flushLocked(sessionID) }
    }

    /// Flushes all pending session journals to disk synchronously (graceful host quit).
    func flushAll() {
        queue.sync {
            for sessionID in Array(pending.keys) {
                flushLocked(sessionID)
            }
        }
    }

    func remove(sessionID: UUID) {
        queue.sync {
            flushTimers[sessionID]?.cancel()
            flushTimers.removeValue(forKey: sessionID)
            pending.removeValue(forKey: sessionID)
            if let last = sequences.removeValue(forKey: sessionID) {
                if retiredSequences.count >= maxRetiredSequences {
                    let dropCount = retiredSequences.count - (maxRetiredSequences / 2)
                    for key in retiredSequences.sorted(by: { $0.value < $1.value }).prefix(dropCount).map(\.key) {
                        retiredSequences.removeValue(forKey: key)
                    }
                }
                retiredSequences[sessionID] = max(last, retiredSequences[sessionID] ?? 0)
                persistRetiredSequencesLocked()
            }
            try? FileManager.default.removeItem(at: fileURL(for: sessionID))
        }
    }

    // MARK: - Persistence

    private var retiredSequencesURL: URL {
        rootURL.appendingPathComponent(retiredSequencesFileName)
    }

    private func loadRetiredSequencesLocked() {
        guard let data = try? Data(contentsOf: retiredSequencesURL),
              let decoded = try? JSONDecoder().decode([String: UInt64].self, from: data) else { return }
        for (key, value) in decoded {
            if let id = UUID(uuidString: key) {
                retiredSequences[id] = max(retiredSequences[id] ?? 0, value)
            }
        }
        Self.applyPrivateFilePermissions(at: retiredSequencesURL)
    }

    private func persistRetiredSequencesLocked() {
        let encoded = Dictionary(uniqueKeysWithValues: retiredSequences.map { ($0.key.uuidString, $0.value) })
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        let temp = retiredSequencesURL.appendingPathExtension("tmp")
        do {
            try Self.ensurePrivateDirectory(at: rootURL)
            try data.write(to: temp, options: .atomic)
            Self.applyPrivateFilePermissions(at: temp)
            if FileManager.default.fileExists(atPath: retiredSequencesURL.path) {
                _ = try FileManager.default.replaceItemAt(retiredSequencesURL, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: retiredSequencesURL)
            }
            Self.applyPrivateFilePermissions(at: retiredSequencesURL)
        } catch {
            logger.warning("Failed to persist retired journal sequences: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: temp)
        }
    }

    private func fileURL(for sessionID: UUID) -> URL {
        rootURL.appendingPathComponent("\(sessionID.uuidString).jsonl")
    }

    private func scheduleFlushLocked(_ sessionID: UUID) {
        guard flushTimers[sessionID] == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + flushInterval, repeating: flushInterval)
        timer.setEventHandler { [weak self] in
            self?.flushLocked(sessionID)
            if (self?.pending[sessionID] ?? []).isEmpty {
                timer.cancel()
                self?.flushTimers.removeValue(forKey: sessionID)
            }
        }
        timer.resume()
        flushTimers[sessionID] = timer
    }

    private func flushLocked(_ sessionID: UUID) {
        guard let events = pending[sessionID], !events.isEmpty else { return }
        do {
            try Self.ensurePrivateDirectory(at: rootURL)
            let url = fileURL(for: sessionID)
            let handle = try FileHandle.orCreate(at: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            for event in events {
                var data = try JSONEncoder.journal().encode(event)
                data.append(0x0A)
                try handle.write(contentsOf: data)
            }
            try handle.synchronize()
            pending[sessionID] = []
            Self.applyPrivateFilePermissions(at: url)
            compactIfNeededLocked(sessionID)
        } catch {
            logger.warning("Journal flush failed for \(sessionID.uuidString): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Keeps the journal file under the byte budget by rewriting it with the
    /// newest `maxEventsOnCompact` entries.
    private func compactIfNeededLocked(_ sessionID: UUID) {
        let url = fileURL(for: sessionID)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int,
              size > maxFileBytes else { return }
        let kept = readAllLocked(sessionID).suffix(maxEventsOnCompact)
        let temp = url.appendingPathExtension("tmp")
        do {
            var out = Data()
            for event in kept {
                var line = try JSONEncoder.journal().encode(event)
                line.append(0x0A)
                out.append(line)
            }
            try out.write(to: temp, options: .atomic)
            Self.applyPrivateFilePermissions(at: temp)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
            Self.applyPrivateFilePermissions(at: url)
            logger.info("Compacted journal for session \(sessionID.uuidString) to \(kept.count) events")
        } catch {
            logger.warning("Journal compaction failed: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: temp)
        }
    }

    private func readAllLocked(_ sessionID: UUID) -> [Event] {
        let url = fileURL(for: sessionID)
        guard let data = try? Data(contentsOf: url) else { return [] }
        var events: [Event] = []
        var remainder = data
        while let newline = remainder.firstIndex(of: 0x0A) {
            let line = remainder[remainder.startIndex..<newline]
            remainder = remainder[remainder.index(after: newline)...]
            if let event = try? JSONDecoder.journal().decode(Event.self, from: line) {
                events.append(event)
            }
        }
        return events
    }

    /// Incremental tail-read that seeks backward from EOF in chunks so loading
    /// the last sequence number never reads an entire multi-MB journal into memory.
    private static func lastLine(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }

        let chunkSize: UInt64 = 4096
        var position = fileSize
        var buffer = Data()

        while position > 0 {
            let readSize = min(chunkSize, position)
            position -= readSize
            guard (try? handle.seek(toOffset: position)) != nil,
                  let chunk = try? handle.read(upToCount: Int(readSize)),
                  !chunk.isEmpty else { break }

            buffer.insert(contentsOf: chunk, at: 0)

            // Strip trailing newlines once at the end.
            var end = buffer.endIndex
            while end > buffer.startIndex, buffer[buffer.index(before: end)] == 0x0A {
                end = buffer.index(before: end)
            }
            if end == buffer.startIndex {
                buffer.removeAll()
                continue
            }
            if end < buffer.endIndex {
                buffer = Data(buffer[buffer.startIndex..<end])
            }

            if let newline = buffer.lastIndex(of: 0x0A) {
                return Data(buffer[buffer.index(after: newline)..<buffer.endIndex])
            }
            if position == 0 {
                return buffer
            }
        }
        return nil
    }

    private static func ensurePrivateDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func applyPrivateFilePermissions(at url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

private extension JSONEncoder {
    static func journal() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static func journal() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension FileHandle {
    /// Opens for writing, creating the file with `0o600` permissions when it does not exist.
    static func orCreate(at url: URL) throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        } else {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return try FileHandle(forWritingTo: url)
    }
}

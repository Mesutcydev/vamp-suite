#if os(macOS)
import XCTest
import Foundation
@testable import HostApp
@testable import SharedModels
@testable import SharedProtocol
@testable import TransportWebRTC

final class PersistentSessionResilienceAuditTests: XCTestCase {

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vamp-session-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func waitUntil(
        timeout: TimeInterval = 3.0,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    // MARK: - HostSessionJournal

    func testHostSessionJournalOldestFirstPaginationAndEventsPage() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal = HostSessionJournal(rootURL: dir)
        let sessionID = UUID()

        for index in 1...7 {
            let seq = journal.append(
                sessionID: sessionID,
                type: .agentPrompt,
                payload: Data("event-\(index)".utf8)
            )
            XCTAssertEqual(seq, UInt64(index))
        }
        journal.flush(sessionID: sessionID)

        // events(sessionID:after:limit:) returns oldest-first prefix, never newest suffix.
        let oldestThree = journal.events(sessionID: sessionID, after: 0, limit: 3)
        XCTAssertEqual(oldestThree.map(\.sequence), [1, 2, 3])

        // Paginate completely via eventsPage without skipping any sequence.
        let page1 = journal.eventsPage(sessionID: sessionID, after: 0, limit: 3)
        XCTAssertEqual(page1.events.map(\.sequence), [1, 2, 3])
        XCTAssertTrue(page1.hasMore)
        XCTAssertEqual(page1.nextSequence, 3)

        let page2 = journal.eventsPage(sessionID: sessionID, after: page1.nextSequence, limit: 3)
        XCTAssertEqual(page2.events.map(\.sequence), [4, 5, 6])
        XCTAssertTrue(page2.hasMore)
        XCTAssertEqual(page2.nextSequence, 6)

        let page3 = journal.eventsPage(sessionID: sessionID, after: page2.nextSequence, limit: 3)
        XCTAssertEqual(page3.events.map(\.sequence), [7])
        XCTAssertFalse(page3.hasMore)
        XCTAssertEqual(page3.nextSequence, 7)
    }

    func testHostSessionJournalRetiredSequencesSurvivesReload() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let firstJournal = HostSessionJournal(rootURL: dir)
        for _ in 1...4 {
            firstJournal.append(sessionID: sessionID, type: .taskPlan, payload: Data("{}".utf8))
        }
        firstJournal.flush(sessionID: sessionID)
        firstJournal.remove(sessionID: sessionID)

        // Fresh instance simulates host restart: sequences must continue above retired 4.
        let reloadedJournal = HostSessionJournal(rootURL: dir)
        reloadedJournal.load()
        let nextSeq = reloadedJournal.append(sessionID: sessionID, type: .taskPlan, payload: Data("{}".utf8))
        XCTAssertEqual(nextSeq, 5)
    }

    func testHostSessionJournalEnforces0700DirAnd0600FilePermissions() throws {
        let dir = try makeTempDirectory().appendingPathComponent("journal-sub", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let journal = HostSessionJournal(rootURL: dir)
        let keptSession = UUID()
        let retiredSession = UUID()

        journal.append(sessionID: keptSession, type: .sessionAttached, payload: Data())
        journal.flush(sessionID: keptSession)

        journal.append(sessionID: retiredSession, type: .sessionAttached, payload: Data())
        journal.flush(sessionID: retiredSession)
        journal.remove(sessionID: retiredSession)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let dirMode = ((dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(dirMode, 0o700)

        let jsonlURL = dir.appendingPathComponent("\(keptSession.uuidString).jsonl")
        let jsonlAttrs = try FileManager.default.attributesOfItem(atPath: jsonlURL.path)
        let jsonlMode = ((jsonlAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(jsonlMode, 0o600)

        let retiredURL = dir.appendingPathComponent("retired_sequences.json")
        let retiredAttrs = try FileManager.default.attributesOfItem(atPath: retiredURL.path)
        let retiredMode = ((retiredAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(retiredMode, 0o600)
    }

    func testHostSessionJournalLastLineIncrementalTailReadAcrossMultipleChunks() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let journal = HostSessionJournal(rootURL: dir)
        let largePayload = Data(repeating: 0x41, count: 512)

        // Write 35 events (~25 KB+, well past the 4096-byte incremental tail-read chunk size).
        for _ in 1...35 {
            journal.append(sessionID: sessionID, type: .providerSemantic, payload: largePayload)
        }
        journal.flush(sessionID: sessionID)

        // Append extra trailing newlines to verify tail-read strips them cleanly.
        let fileURL = dir.appendingPathComponent("\(sessionID.uuidString).jsonl")
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n\n".utf8))
        try handle.close()

        let reloaded = HostSessionJournal(rootURL: dir)
        reloaded.load()
        XCTAssertEqual(reloaded.lastSequence(sessionID: sessionID), 35)
        XCTAssertEqual(reloaded.append(sessionID: sessionID, type: .providerSemantic, payload: Data()), 36)
    }

    // MARK: - HostTerminalService Secret Stripping Before Journaling

    func testHostTerminalServiceStripsStartupCommandAndLaunchArgumentsBeforeJournaling() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal = HostSessionJournal(rootURL: dir)
        let service = HostTerminalService()
        service.journal = journal
        defer { service.sessionDidEnd(notifyClient: false, reason: "test-cleanup") }

        let sessionID = UUID()
        let terminalID = UUID()
        let openMessage = TerminalOpenMessage(
            sessionID: sessionID,
            terminalID: terminalID,
            cols: 80,
            rows: 24,
            term: "xterm-256color",
            startupCommand: "export API_TOKEN=super_secret_startup_999 && true",
            workspaceID: nil,
            workingDirectory: nil,
            launchExecutable: nil,
            launchArguments: ["--secret-arg", "launch_secret_value_888"]
        )

        service.handleOpen(openMessage)

        let journaled = await waitUntil(timeout: 3.0) {
            journal.events(sessionID: sessionID, after: 0, limit: 10).contains(where: { $0.type == .terminalOpened })
        }
        XCTAssertTrue(journaled, "Expected .terminalOpened event in journal")

        let event = try XCTUnwrap(
            journal.events(sessionID: sessionID, after: 0, limit: 10).first(where: { $0.type == .terminalOpened })
        )
        let decoded = try JSONDecoder().decode(TerminalOpenMessage.self, from: event.payload)
        XCTAssertNil(decoded.startupCommand)
        XCTAssertTrue(decoded.launchArguments.isEmpty)

        let rawPayloadText = String(decoding: event.payload, as: UTF8.self)
        XCTAssertFalse(rawPayloadText.contains("super_secret_startup_999"))
        XCTAssertFalse(rawPayloadText.contains("launch_secret_value_888"))
    }

    // MARK: - HostAgentSemanticService Symlink Escape Protection

    func testHostAgentSemanticServiceRejectsSymlinkEscapingHome() async throws {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let escapeLinkURL = homeURL.appendingPathComponent(".vamp-audit-escape-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(atPath: escapeLinkURL.path, withDestinationPath: "/tmp")
        defer { try? FileManager.default.removeItem(at: escapeLinkURL) }

        let service = HostAgentSemanticService(workspaceService: nil)
        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ProviderSemanticEventMessage] = []
            func append(_ message: ProviderSemanticEventMessage) { lock.withLock { items.append(message) } }
            var isEmpty: Bool { lock.withLock { items.isEmpty } }
            var first: ProviderSemanticEventMessage? { lock.withLock { items.first } }
        }
        let receivedEvents = EventBox()
        service.sendEnvelope = { envelope in
            if let message = try? envelope.decodeProviderSemanticEvent() {
                receivedEvents.append(message)
            }
        }

        let prompt = AgentPromptMessage(
            sessionID: UUID(),
            terminalID: UUID(),
            provider: .claude,
            prompt: "list files",
            workingDirectory: escapeLinkURL.path
        )
        service.handlePrompt(prompt)

        let gotFailure = await waitUntil(timeout: 2.0) {
            !receivedEvents.isEmpty
        }
        XCTAssertTrue(gotFailure)

        let firstEvent = receivedEvents.first
        XCTAssertEqual(firstEvent?.event, .failed("workspace-unavailable"))
    }

    // MARK: - HostOutgoingFileTransferController 0-Byte Completed Progress

    @MainActor
    func testHostOutgoingFileTransferControllerZeroByteCompletedProgressIsOne() {
        let completedEmpty = HostOutgoingFileTransferController.TransferState(
            id: UUID(),
            fileName: "empty.txt",
            transferredBytes: 0,
            totalBytes: 0,
            status: .completed("Saved on client Mac")
        )
        XCTAssertEqual(completedEmpty.progress, 1.0, accuracy: 0.0001)

        let sendingEmpty = HostOutgoingFileTransferController.TransferState(
            id: UUID(),
            fileName: "empty.txt",
            transferredBytes: 0,
            totalBytes: 0,
            status: .sending
        )
        XCTAssertEqual(sendingEmpty.progress, 0.0, accuracy: 0.0001)

        let partial = HostOutgoingFileTransferController.TransferState(
            id: UUID(),
            fileName: "data.bin",
            transferredBytes: 250,
            totalBytes: 1_000,
            status: .sending
        )
        XCTAssertEqual(partial.progress, 0.25, accuracy: 0.0001)
    }

    // MARK: - Sleep Detach Contract (HostAppEnvironment.detachForSleep)

    func testSleepDetachContractDetachesWithoutWipingSessions() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let registry = HostSessionRegistry(
            rootURL: dir.appendingPathComponent("sessions", isDirectory: true),
            processSignature: "test-sleep-\(UUID().uuidString)"
        )
        let journal = HostSessionJournal(rootURL: dir.appendingPathComponent("journal", isDirectory: true))
        let terminalService = HostTerminalService(detachedRetentionSeconds: 600)
        terminalService.registry = registry
        terminalService.journal = journal
        defer { terminalService.sessionDidEnd(notifyClient: false, reason: "test-cleanup") }

        let sessionID = UUID()
        let terminalID = UUID()
        terminalService.handleOpen(TerminalOpenMessage(
            sessionID: sessionID,
            terminalID: terminalID,
            cols: 80,
            rows: 24,
            term: "xterm-256color"
        ))

        let spawned = await waitUntil(timeout: 3.0) { terminalService.activeTerminalCount == 1 }
        XCTAssertTrue(spawned, "Expected live PTY before simulated sleep")

        // Mirror HostAppEnvironment.detachForSleep(): detach transport + flushAll() without sessionDidEnd().
        terminalService.transportDetached(sessionID: sessionID)
        journal.flushAll()

        let detachedLogged = await waitUntil(timeout: 2.0) {
            journal.events(sessionID: sessionID, after: 0, limit: 20).contains(where: { $0.type == .sessionDetached })
        }
        XCTAssertTrue(detachedLogged, "Expected .sessionDetached persisted in journal")
        XCTAssertEqual(terminalService.activeTerminalCount, 1, "Sleep detach must NOT kill running PTYs")

        let record = registry.sessionRecord(sessionID)
        XCTAssertEqual(record?.state, .detached)
        XCTAssertEqual(record?.terminals.count, 1)

        // Reattaching after wake resumes the same session seamlessly.
        terminalService.transportAttached(sessionID: sessionID)
        let reattached = await waitUntil(timeout: 2.0) {
            registry.sessionRecord(sessionID)?.state == .running
        }
        XCTAssertTrue(reattached)
        XCTAssertEqual(terminalService.activeTerminalCount, 1)
    }

    // MARK: - HostBrowserControlService Automatic Pairing Refresh

    func testHostBrowserControlServiceAutomaticPairingRefreshKeepsRevokeSessionFalse() async throws {
        let service = HostBrowserControlService()
        service.terminalModeProvider = { true }
        let port = UInt16.random(in: 32000...47000)
        service.start(port: port, tailscaleHost: nil)
        defer { service.stopSync() }

        let started = await waitUntil(timeout: 3.0) { service.currentStatus().running }
        XCTAssertTrue(started, "Browser control listener failed to start")

        let initialStatus = service.currentStatus()
        let initialCode = initialStatus.pairingCode

        func postPair(_ code: String) async throws -> (status: Int, data: Data) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/pair")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["code": code])
            request.timeoutInterval = 3
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
        }

        // Pair a legitimate browser and capture its active bearer token.
        let pairResult = try await postPair(initialCode)
        XCTAssertEqual(pairResult.status, 200)
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: pairResult.data) as? [String: Any])
        let activeToken = try XCTUnwrap(parsed["token"] as? String)
        XCTAssertFalse(activeToken.isEmpty)

        func readPrivateBrowserToken(_ target: HostBrowserControlService) -> String? {
            _ = target.currentStatus() // serialize with service queue
            for child in Mirror(reflecting: target).children where child.label == "browserToken" {
                return child.value as? String
            }
            return nil
        }

        XCTAssertEqual(readPrivateBrowserToken(service), activeToken)

        // Exhausting the wrong-code guess budget triggers automatic code rotation with revokeSession: false.
        let wrongCode = initialCode == "999999999999" ? "999999999998" : "999999999999"
        for _ in 1...HostBrowserControlService.maxPairFailuresPerWindow {
            let attempt = try await postPair(wrongCode)
            XCTAssertEqual(attempt.status, 401)
        }

        let rotatedStatus = service.currentStatus()
        XCTAssertNotEqual(rotatedStatus.pairingCode, initialCode, "Automatic rotation must issue a fresh pairing code")
        XCTAssertEqual(
            readPrivateBrowserToken(service),
            activeToken,
            "Automatic pairing-code refresh must preserve the active browser session (revokeSession: false)"
        )

        // Contrast with explicit manual rotation, which revokes the active browser session.
        _ = service.rotatePairingCode()
        XCTAssertNil(readPrivateBrowserToken(service), "Manual rotatePairingCode() must revoke the browser token")
    }
}
#endif

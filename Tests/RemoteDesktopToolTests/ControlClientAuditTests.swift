import XCTest
import Foundation
@testable import SharedModels
@testable import SharedUtilities
@testable import SharedUI
@testable import SharedProtocol
@testable import TransportWebRTC
@testable import ClientiOS
@testable import ScreenSharingRFB

// MARK: - Private Transport Mock

@MainActor
private final class AuditMockTransportController: RemoteSessionControlling {
    let transportID: String
    let transportKind: RemoteTransportKind
    var isSessionActive: Bool
    var isStreamingActive: Bool
    var isViewOnlySession: Bool
    var activeHostDisplayName: String?
    var activeSessionStartedAt: Date?
    var disconnectReasons: [String] = []

    init(
        id: String,
        kind: RemoteTransportKind,
        hostName: String?,
        isSessionActive: Bool,
        isStreamingActive: Bool,
        isViewOnly: Bool = false
    ) {
        self.transportID = id
        self.transportKind = kind
        self.activeHostDisplayName = hostName
        self.isSessionActive = isSessionActive
        self.isStreamingActive = isStreamingActive
        self.isViewOnlySession = isViewOnly
        self.activeSessionStartedAt = isSessionActive ? Date() : nil
    }

    func disconnectTransport(reason: String) async {
        disconnectReasons.append(reason)
        isSessionActive = false
        isStreamingActive = false
    }
}

// MARK: - Tests

final class ControlClientAuditTests: XCTestCase {

    // MARK: - VampDistributionPolicy & StorePrivateNetworkConnectionPolicy

    func testVampDistributionPolicyIPv4MappedIPv6NormalizationTailnetAndAppWindowGating() {
        let mappedTailnetBytes: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 100, 64, 0, 1]
        XCTAssertEqual(VampDistributionPolicy.normalizedAddress(mappedTailnetBytes), [100, 64, 0, 1])
        XCTAssertTrue(VampDistributionPolicy.isTailscaleAddress(mappedTailnetBytes))
        XCTAssertTrue(VampDistributionPolicy.isTailscaleHost("::ffff:100.64.0.1"))
        XCTAssertTrue(VampDistributionPolicy.isTailscaleHost("[::ffff:100.64.0.1]"))
        XCTAssertTrue(VampDistributionPolicy.isTailnetDestination("::ffff:100.64.0.1"))
        XCTAssertFalse(VampDistributionPolicy.isTailscaleHost("192.168.1.25"))

        // Backward-compatibility facade StorePrivateNetworkConnectionPolicy agrees with VampDistributionPolicy.
        XCTAssertTrue(StorePrivateNetworkConnectionPolicy.isTailscaleAddress(mappedTailnetBytes))
        XCTAssertTrue(StorePrivateNetworkConnectionPolicy.isTailscaleHost("::ffff:100.64.0.1"))
        XCTAssertEqual(
            StorePrivateNetworkConnectionPolicy.requiresPrivateNetwork(
                bundleIdentifier: VampDistributionPolicy.streamBundleIdentifier,
                distributionChannel: "app-store"
            ),
            VampDistributionPolicy.requiresPrivateNetwork(
                bundleIdentifier: VampDistributionPolicy.streamBundleIdentifier,
                distributionChannel: "app-store"
            )
        )

        let lanInterfaces = [
            VampDistributionPolicy.NetworkInterface(
                name: "en0",
                address: [192, 168, 1, 10],
                netmask: [255, 255, 255, 0],
                isUp: true
            )
        ]

        // Website builds allow app-window streaming over Tailscale and LAN.
        let websitePolicy = VampDistributionPolicy(
            bundleIdentifier: VampDistributionPolicy.controlIOSBundleIdentifier,
            distributionChannel: "website"
        )
        XCTAssertTrue(websitePolicy.allowsAppWindowStreaming(toHost: "100.64.0.1"))
        XCTAssertTrue(websitePolicy.allowsAppWindowStreaming(toHost: "mac.tail1234.ts.net"))

        // App Store builds gate app-window streaming to physical LAN (rejecting nil, tailnet, and ::ffff: tailnet).
        let storePolicy = VampDistributionPolicy(
            bundleIdentifier: VampDistributionPolicy.controlIOSBundleIdentifier,
            distributionChannel: "app-store"
        )
        XCTAssertFalse(storePolicy.allowsAppWindowStreaming(toHost: nil))
        XCTAssertFalse(storePolicy.allowsAppWindowStreaming(toHost: ""))
        XCTAssertFalse(storePolicy.allowsAppWindowStreaming(toHost: "100.64.0.1", interfaces: lanInterfaces))
        XCTAssertFalse(storePolicy.allowsAppWindowStreaming(toHost: "::ffff:100.64.0.1", interfaces: lanInterfaces))
        XCTAssertFalse(storePolicy.allowsAppWindowStreaming(toHost: "mac.tail1234.ts.net", interfaces: lanInterfaces))
        XCTAssertFalse(
            storePolicy.allowsAppWindowStreaming(
                toHost: "mac.home",
                resolvedAddresses: [mappedTailnetBytes],
                interfaces: lanInterfaces
            )
        )
        XCTAssertTrue(
            storePolicy.allowsAppWindowStreaming(
                toHost: "192.168.1.25",
                interfaces: lanInterfaces
            )
        )
    }

    // MARK: - ComposedDraft

    func testComposedDraftByteBoundedChunkingOnEmojiZWJAndPrepareStates() {
        XCTAssertEqual(ComposedDraft.prepare(""), .empty)
        XCTAssertEqual(ComposedDraft.prepare("\u{0000}\u{0007}\u{007F}\u{FFFC}"), .emptyAfterStripping)

        let ready = ComposedDraft.prepare("hello\u{0007}\nworld")
        XCTAssertEqual(ready, .ready(steps: ["hello", nil, "world"], strippedScalarCount: 1))
        XCTAssertTrue(ready.hasSendableSteps)
        XCTAssertFalse(ready.isEmptyAfterStripping)

        // ZWJ family emoji: 1 Swift Character, 25 UTF-8 bytes, 11 UTF-16 code units (22 UTF-16 bytes).
        let emoji = "👨‍👩‍👧‍👦"
        let draft = String(repeating: emoji, count: 25)
        let preparation = ComposedDraft.prepare(
            draft,
            maxRun: 2_000,
            maxUTF8Bytes: 100,
            maxUTF16Bytes: 100
        )

        guard case .ready(let steps, let stripped) = preparation else {
            return XCTFail("Expected .ready preparation")
        }
        XCTAssertEqual(stripped, 0)
        XCTAssertGreaterThan(steps.count, 1)

        var reconstructed = ""
        for step in steps {
            let chunk = try? XCTUnwrap(step)
            XCTAssertNotNil(chunk)
            if let chunk {
                XCTAssertLessThanOrEqual(chunk.utf8.count, 100)
                XCTAssertLessThanOrEqual(chunk.utf16.count * MemoryLayout<UInt16>.size, 100)
                reconstructed.append(chunk)
            }
        }
        XCTAssertEqual(reconstructed, draft, "Emoji ZWJ clusters must remain intact across chunk boundaries")
    }

    // MARK: - DeclaredAgeRangeGateModel

    @MainActor
    func testDeclaredAgeRangeGateModelCancellationDoesNotMarkCompletedOrAllowed() async {
        let model = DeclaredAgeRangeGateModel(isStoreDistribution: true)
        XCTAssertTrue(model.requiresBlockingCheck)
        XCTAssertFalse(model.hasCompletedInitialCheck)
        XCTAssertTrue(model.isPendingInitialCheck)
        XCTAssertEqual(model.presentationState, .pendingInitialCheck)
        XCTAssertTrue(model.isGateActive)

        var sawCancellation = false
        do {
            try await model.performCheck(isStoreDistribution: true) {
                throw CancellationError()
            }
        } catch is CancellationError {
            sawCancellation = true
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(sawCancellation)
        XCTAssertFalse(model.isChecking)
        XCTAssertFalse(model.hasCompletedInitialCheck, "CancellationError must not mark initial check completed")
        XCTAssertTrue(model.isPendingInitialCheck, "Model must remain pending initial check after cancellation")
        XCTAssertTrue(model.requiresBlockingCheck)
        XCTAssertEqual(model.presentationState, .pendingInitialCheck)
        XCTAssertTrue(model.isGateActive)

        // Subsequent non-cancelled check resolves cleanly to blocked, then forced retry to allowed.
        await model.performCheck(isStoreDistribution: true) {
            .blockedUnderMinimumAge(minimumAge: 13)
        }
        XCTAssertTrue(model.hasCompletedInitialCheck)
        XCTAssertFalse(model.isPendingInitialCheck)
        XCTAssertTrue(model.isBlocked)
        XCTAssertEqual(model.presentationState, .blocked(minimumAge: 13))

        await model.performCheck(force: true, isStoreDistribution: true) {
            .allowed
        }
        XCTAssertTrue(model.hasCompletedInitialCheck)
        XCTAssertFalse(model.isBlocked)
        XCTAssertEqual(model.presentationState, .allowed)
        XCTAssertFalse(model.isGateActive)
    }

    // MARK: - ClientTerminalSessionManager

    @MainActor
    func testClientTerminalSessionManagerAcceptsSeqZeroAndPreservesPendingInputFIFO() throws {
        let sessionID = UUID()
        var sentEnvelopes: [DataChannelEnvelope] = []
        var failNextInput = false

        let manager = ClientTerminalSessionManager()
        manager.activate(sessionID: sessionID) { envelope in
            if envelope.kind == .terminalInput, failNextInput {
                failNextInput = false
                throw NSError(domain: "TransientSCTP", code: 1)
            }
            sentEnvelopes.append(envelope)
        }

        XCTAssertTrue(manager.open(cols: 80, rows: 24))
        let terminalID = try XCTUnwrap(manager.terminalID)
        XCTAssertTrue(manager.receiveReady(TerminalReadyMessage(sessionID: sessionID, terminalID: terminalID, cols: 80, rows: 24)))

        // Sequence 0 output must be accepted (not dropped by a 0-initialized watermark).
        let seq0 = TerminalOutputMessage(sessionID: sessionID, terminalID: terminalID, data: Data("prompt$ ".utf8), sequence: 0)
        XCTAssertTrue(manager.receiveOutput(seq0))
        XCTAssertEqual(manager.output.count, 1)
        XCTAssertEqual(manager.output.first?.sequence, 0)

        // Duplicate seq 0 is deduped, seq 1 is accepted.
        XCTAssertFalse(manager.receiveOutput(seq0))
        let seq1 = TerminalOutputMessage(sessionID: sessionID, terminalID: terminalID, data: Data("ok\n".utf8), sequence: 1)
        XCTAssertTrue(manager.receiveOutput(seq1))
        XCTAssertEqual(manager.output.count, 2)

        // Pending input FIFO: if "ls" fails transiently and "\r" arrives next, combined flush must be "ls\r".
        failNextInput = true
        manager.sendInput(Data("ls".utf8))
        manager.sendInput(Data("\r".utf8))

        let inputEnvelopes = sentEnvelopes.filter { $0.kind == .terminalInput }
        let combinedSent = try inputEnvelopes.map { try $0.decodeTerminalInput().data }.reduce(Data(), +)
        XCTAssertEqual(String(decoding: combinedSent, as: UTF8.self), "ls\r")
    }

    // MARK: - ClientFileTransferManager 0-Byte Completed Progress

    @MainActor
    func testClientFileTransferManagerZeroByteCompletedProgressIsOne() {
        let completedZero = ClientFileTransferManager.TransferState(
            id: UUID(),
            direction: .toMac,
            fileName: "empty.txt",
            transferredBytes: 0,
            totalBytes: 0,
            status: .completed("Saved")
        )
        XCTAssertEqual(completedZero.progress, 1.0, accuracy: 0.0001)

        let receivingZero = ClientFileTransferManager.TransferState(
            id: UUID(),
            direction: .fromMac,
            fileName: "empty.txt",
            transferredBytes: 0,
            totalBytes: 0,
            status: .receiving
        )
        XCTAssertEqual(receivingZero.progress, 0.0, accuracy: 0.0001)

        let inProgress = ClientFileTransferManager.TransferState(
            id: UUID(),
            direction: .toMac,
            fileName: "archive.zip",
            transferredBytes: 512,
            totalBytes: 2_048,
            status: .sending
        )
        XCTAssertEqual(inProgress.progress, 0.25, accuracy: 0.0001)
    }

    // MARK: - ScreenSharingRFB (KeySymMapper, HeldKeys, Framebuffer, HostStore)

    @MainActor
    func testRFBKeySymMapperHeldKeysFramebufferCapAndHostStoreJumpHostsAndTombstones() throws {
        // Right modifiers (54, 60, 61, 62) and Caps Lock (57).
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 54), RFBKeySymMapper.commandRight)
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 60), RFBKeySymMapper.shiftRight)
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 61), RFBKeySymMapper.optionRight)
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 62), RFBKeySymMapper.controlRight)
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 57), RFBKeySymMapper.capsLock)

        // RFBHeldKeys.releaseAll() releases all active keys and deduplicated modifiers, then clears state.
        var held = RFBHeldKeys()
        let pressA = held.events(keyCode: 0, action: .down, modifiers: [.command, .shift])
        XCTAssertFalse(pressA.isEmpty)
        let pressC = held.events(keyCode: 8, action: .down, modifiers: [.command])
        XCTAssertFalse(pressC.isEmpty)

        let released = held.releaseAll()
        XCTAssertTrue(released.allSatisfy { $0.down == false })
        let releasedSyms = Set(released.map(\.sym))
        XCTAssertTrue(releasedSyms.contains(0x41)) // shifted 'A'
        XCTAssertTrue(releasedSyms.contains(0x63)) // 'c'
        XCTAssertTrue(releasedSyms.contains(RFBKeySymMapper.commandLeft))
        XCTAssertTrue(releasedSyms.contains(RFBKeySymMapper.shiftLeft))
        XCTAssertTrue(held.releaseAll().isEmpty)

        // RFBFramebuffer enforces 256 MiB maxFramebufferBytes cap on init and resize.
        XCTAssertEqual(RFBFramebuffer.maxFramebufferBytes, 256 * 1024 * 1024)
        XCTAssertThrowsError(try RFBFramebuffer(width: 16_384, height: 16_384)) { error in
            XCTAssertEqual(error as? RFBDecoderError, .invalidDimensions(width: 16_384, height: 16_384))
        }
        let validFB = try RFBFramebuffer(width: 64, height: 64)
        XCTAssertThrowsError(try validFB.resize(width: 16_384, height: 8_192)) { error in
            XCTAssertEqual(error as? RFBDecoderError, .invalidDimensions(width: 16_384, height: 8_192))
        }

        // ScreenSharingLibraryViewModel (ScreenSharingHostStore.swift): jump-host endpointKey uniqueness + ordered tombstones.
        let suiteName = "vamp.rfb.audit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ScreenSharingLibraryViewModel(defaults: defaults, cloudStore: nil)
        let hostViaJumpA = SavedScreenSharingHost(
            displayName: "Mac via Jump A",
            hostname: "127.0.0.1",
            port: 5900,
            authMode: .none,
            remembersPassword: false,
            sshTunnel: SSHTunnelConfiguration(enabled: true, sshHost: "jump-a.example", sshPort: 22, sshUsername: "alice")
        )
        let hostViaJumpB = SavedScreenSharingHost(
            displayName: "Mac via Jump B",
            hostname: "127.0.0.1",
            port: 5900,
            authMode: .none,
            remembersPassword: false,
            sshTunnel: SSHTunnelConfiguration(enabled: true, sshHost: "jump-b.example", sshPort: 22, sshUsername: "alice")
        )
        let savedA = store.saveHost(hostViaJumpA, password: nil)
        let savedB = store.saveHost(hostViaJumpB, password: nil)
        XCTAssertEqual(store.savedHosts.count, 2, "Distinct SSH jump hosts targeting 127.0.0.1:5900 must remain separate entries")
        XCTAssertNotEqual(savedA.id, savedB.id)

        // Saving the same jump host endpoint updates in place rather than duplicating.
        var renamedA = hostViaJumpA
        renamedA.id = UUID()
        renamedA.displayName = "Mac via Jump A (Updated)"
        let updatedA = store.saveHost(renamedA, password: nil)
        XCTAssertEqual(store.savedHosts.count, 2)
        XCTAssertEqual(updatedA.id, savedA.id)

        // Ordered tombstones: newest 200 tombstones are retained when merging > 200 deletions.
        var remoteTombstones: [UUID: Date] = [:]
        let oldestDeletedID = UUID()
        let newestDeletedID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        remoteTombstones[oldestDeletedID] = baseDate
        for i in 1...205 {
            remoteTombstones[UUID()] = baseDate.addingTimeInterval(Double(i))
        }
        remoteTombstones[newestDeletedID] = baseDate.addingTimeInterval(1_000)

        let resurrectedNewest = SavedScreenSharingHost(
            id: newestDeletedID,
            displayName: "Should Stay Deleted",
            hostname: "192.168.1.90",
            authMode: .none,
            remembersPassword: false
        )
        store.mergeCloudHosts([resurrectedNewest], remoteTombstones: remoteTombstones)
        XCTAssertFalse(store.savedHosts.contains(where: { $0.id == newestDeletedID }), "Newest tombstone must suppress resurrection")

        // Oldest tombstone beyond the 200 cap was trimmed cleanly in timestamp order.
        let resurrectedOldest = SavedScreenSharingHost(
            id: oldestDeletedID,
            displayName: "Trimmed Old Tombstone",
            hostname: "192.168.1.91",
            authMode: .none,
            remembersPassword: false
        )
        store.mergeCloudHosts([resurrectedOldest], remoteTombstones: [:])
        XCTAssertTrue(store.savedHosts.contains(where: { $0.id == oldestDeletedID }))
    }

    // MARK: - ActiveTransportRegistry & RemoteSessionControlling

    @MainActor
    func testActiveTransportRegistryMultiTransportAndDisconnectAll() async {
        let registry = ActiveTransportRegistry()
        let syncController = AuditMockTransportController(
            id: "sync-1",
            kind: .vampSync,
            hostName: "Mac Studio",
            isSessionActive: true,
            isStreamingActive: true
        )
        let rfbController = AuditMockTransportController(
            id: "rfb-1",
            kind: .screenSharingRFB,
            hostName: "MacBook Pro",
            isSessionActive: true,
            isStreamingActive: false,
            isViewOnly: true
        )

        var assistantActive = true
        var assistantDisconnectReason: String?

        registry.register(syncController)
        registry.register(rfbController)
        registry.register(
            id: "assistant-1",
            kind: .assistant,
            snapshotProvider: {
                guard assistantActive else { return nil }
                return ActiveRemoteSessionSummary(
                    id: "assistant-1",
                    transport: .assistant,
                    hostName: "Home Mac",
                    isStreamingVideo: true,
                    isConnectingOrReconnecting: false,
                    isViewOnly: false,
                    startedAt: Date()
                )
            },
            disconnectHandler: { reason in
                assistantDisconnectReason = reason
                assistantActive = false
            }
        )

        XCTAssertTrue(registry.hasAnyActiveStream)
        XCTAssertTrue(registry.hasAnyActiveSession)
        XCTAssertEqual(registry.activeSessions.count, 3)
        XCTAssertEqual(registry.sessions(for: .vampSync).count, 1)
        XCTAssertEqual(registry.sessions(for: .screenSharingRFB).count, 1)
        XCTAssertEqual(registry.sessions(for: .assistant).count, 1)
        XCTAssertFalse(registry.areAllActiveSessionsViewOnly)

        await registry.disconnectAll(reason: "age-gate-blocked")

        XCTAssertEqual(registry.lastDisconnectReason, "age-gate-blocked")
        XCTAssertEqual(syncController.disconnectReasons, ["age-gate-blocked"])
        XCTAssertEqual(rfbController.disconnectReasons, ["age-gate-blocked"])
        XCTAssertEqual(assistantDisconnectReason, "age-gate-blocked")
        XCTAssertFalse(registry.hasAnyActiveStream)
        XCTAssertFalse(registry.hasAnyActiveSession)
        XCTAssertTrue(registry.activeSessions.isEmpty)
    }

    // MARK: - AgentControlRoomModel

    @MainActor
    func testAgentControlRoomModelAggregatesSessionsTaskPlansApprovalsAndLiveActivity() {
        let model = AgentControlRoomModel()
        XCTAssertEqual(model.liveActivitySummary, "No active agents")
        XCTAssertEqual(model.runningAgentCount, 0)
        XCTAssertFalse(model.hasPendingApprovals)

        let sessionID = UUID()
        let claudeTerminalID = UUID()
        let codexTerminalID = UUID()

        // 1. Ingest a streaming Claude session with a task plan (1/2 completed).
        model.applyProviderSemanticEvent(
            ProviderSemanticEventMessage(
                sessionID: sessionID,
                terminalID: claudeTerminalID,
                provider: .claude,
                event: .messageDelta("Refactoring transport auth...")
            ),
            hostID: "host-1",
            hostName: "Mac Studio"
        )
        let plan = SessionTaskPlan(
            sessionID: sessionID,
            terminalID: claudeTerminalID,
            title: "Wave 4 Audit",
            tasks: [
                SessionTask(order: 0, title: "Write tests", status: .completed),
                SessionTask(order: 1, title: "Verify syntax", status: .running)
            ],
            state: .running,
            source: .native
        )
        model.applyTaskPlanEvent(
            SessionTaskEventMessage(
                sessionID: sessionID,
                terminalID: claudeTerminalID,
                event: .planCreated(plan)
            ),
            hostID: "host-1",
            hostName: "Mac Studio"
        )

        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.activeHostCount, 1)
        XCTAssertEqual(model.runningAgentCount, 1)
        XCTAssertEqual(model.completedTaskCount, 1)
        XCTAssertEqual(model.totalTaskCount, 2)
        XCTAssertEqual(model.liveActivitySummary, "Claude · 1/2 tasks")

        // 2. Second session on another host requests approval.
        model.applyProviderSemanticEvent(
            ProviderSemanticEventMessage(
                sessionID: UUID(),
                terminalID: codexTerminalID,
                provider: .codex,
                event: .permissionRequested("git push origin main")
            ),
            hostID: "host-2",
            hostName: "MacBook Pro"
        )

        XCTAssertEqual(model.sessions.count, 2)
        XCTAssertEqual(model.activeHostCount, 2)
        XCTAssertTrue(model.hasPendingApprovals)
        XCTAssertEqual(model.pendingApprovals.count, 1)
        XCTAssertEqual(model.pendingApprovals.first?.command, "git push origin main")
        XCTAssertEqual(model.liveActivitySummary, "Codex waiting for approval")

        // 3. Resolving the approval invokes callback and updates Live Activity summary.
        var resolvedApproval: (command: String, approved: Bool)?
        model.onResolveApproval = { item, approved in
            resolvedApproval = (item.command, approved)
        }
        if let approvalID = model.pendingApprovals.first?.id {
            model.resolveApproval(id: approvalID, approved: true)
        }
        XCTAssertEqual(resolvedApproval?.command, "git push origin main")
        XCTAssertEqual(resolvedApproval?.approved, true)
        XCTAssertFalse(model.hasPendingApprovals)
        XCTAssertEqual(model.runningAgentCount, 2)
        XCTAssertEqual(model.liveActivitySummary, "2 agents active · 1/2")
    }
}

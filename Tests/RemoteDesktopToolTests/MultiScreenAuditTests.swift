import XCTest
@testable import ClientiOS
@testable import Diagnostics
@testable import Discovery
@testable import HostApp
@testable import InputControl
@testable import ScreenSharingRFB
@testable import SharedModels
@testable import SharedProtocol
@testable import SharedUtilities
@testable import TransportWebRTC

private final class MultiScreenMockSessionManager: WebRTCSessionManaging, @unchecked Sendable {
    var connectionState: ConnectionState = .connected
    var peerConnectionState: PeerConnectionState = .connected
    var dataChannelState: DataChannelState = .open
    var mediaChannelReadiness = MediaChannelReadiness(dataChannelState: .open, videoTrackAttached: true, audioTrackAttached: false)
    var streamDiagnostics = StreamDiagnostics()
    var videoFrameSubscriberCount = 0

    private let lock = NSLock()
    private var sentEnvelopes: [DataChannelEnvelope] = []
    private var dataContinuation: AsyncStream<DataChannelEnvelope>.Continuation?
    private var pendingEnvelopes: [DataChannelEnvelope] = []

    func prepareSession(id: UUID, role: WebRTCSessionRole) async throws {}
    func createOffer(sessionID: UUID, qualityPreset: StreamQualityPreset, displayID: String?) async throws -> SessionOfferMessage {
        SessionOfferMessage(sessionID: sessionID, sdp: "", qualityPreset: qualityPreset)
    }
    func applyRemoteOffer(_ message: SessionOfferMessage) async throws -> SessionAnswerMessage {
        SessionAnswerMessage(sessionID: message.sessionID, sdp: "")
    }
    func applyRemoteAnswer(_ message: SessionAnswerMessage) async throws {}
    func addRemoteCandidate(_ message: ICECandidateMessage) async throws {}
    func closeSession() async {}
    func sendInputCommand(_ message: InputCommandMessage) async throws {}
    func sendDataMessage(_ message: DataChannelEnvelope) throws {
        lock.lock()
        sentEnvelopes.append(message)
        lock.unlock()
    }
    func configureControlChannelAuth(sessionTokenHex: String?) {}
    func localICECandidates() -> AsyncStream<ICECandidateMessage> { AsyncStream { $0.finish() } }
    func attachVideoSource(_ source: (any VideoFrameSource)?) {}
    func sendVideoFrame(_ frame: VideoFrameData) throws {}
    func receivedVideoFrames() -> AsyncStream<VideoFrameData> { AsyncStream { $0.finish() } }
    func connectionStateUpdates() -> AsyncStream<ConnectionState> { AsyncStream { $0.yield(.connected) } }
    func dataChannelStateUpdates() -> AsyncStream<DataChannelState> { AsyncStream { $0.yield(.open) } }
    func videoChannelStateUpdates() -> AsyncStream<DataChannelState> { AsyncStream { $0.finish() } }
    func receiveDataMessages() -> AsyncStream<DataChannelEnvelope> {
        AsyncStream { continuation in
            lock.lock()
            dataContinuation = continuation
            let pending = pendingEnvelopes
            pendingEnvelopes.removeAll()
            lock.unlock()
            pending.forEach { continuation.yield($0) }
        }
    }

    func emit(_ envelope: DataChannelEnvelope) {
        lock.lock()
        if let continuation = dataContinuation {
            continuation.yield(envelope)
        } else {
            pendingEnvelopes.append(envelope)
        }
        lock.unlock()
    }

    func snapshotSent() -> [DataChannelEnvelope] {
        lock.lock()
        defer { lock.unlock() }
        return sentEnvelopes
    }
}

private final class RecordingConfinementBridge: PlatformInputBridge, @unchecked Sendable {
    var lastRelativeConfinement: DesktopRect?
    var lastAbsolutePoint: DesktopPoint?
    var lastButtonConfinement: DesktopRect?
    func postMouseMove(to point: DesktopPoint) throws { lastAbsolutePoint = point }
    func postMouseMoveRelative(deltaX: Double, deltaY: Double) throws {}
    func postMouseMoveRelative(deltaX: Double, deltaY: Double, confinedTo rect: DesktopRect?) throws {
        lastRelativeConfinement = rect
    }
    func postMouseButton(_ button: MouseButton, action: ButtonAction, at point: DesktopPoint?) throws {}
    func postMouseButton(_ button: MouseButton, action: ButtonAction, at point: DesktopPoint?, confinedTo rect: DesktopRect?) throws {
        lastButtonConfinement = rect
    }
    func postScroll(deltaX: Double, deltaY: Double, isPrecise: Bool) throws {}
    func postKeyEvent(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags) throws {}
    func postTextInput(_ text: String) throws {}
}

private final class NoOpInputService: InputInjectionServiceProtocol, @unchecked Sendable {
    func inject(_ command: InputCommand) async throws {}
    func perform(_ shortcut: ShortcutCommand) async throws {}
}

private final class NoOpEventLogStore: EventLogStoreProtocol, @unchecked Sendable {
    func append(_ item: EventLogItem) async {}
    func recentItems(limit: Int) async -> [EventLogItem] { [] }
    func removeAll() async {}
}

final class MultiScreenAuditTests: XCTestCase {

    // MARK: - DisplayLayoutViewModel

    @MainActor
    func testDisplayLayoutViewModelSwitchLifecycleAndReset() {
        let vm = DisplayLayoutViewModel()
        let d1 = DisplayDescriptor(
            id: "1", name: "Built-in",
            frame: DesktopRect(origin: .zero, size: DesktopSize(width: 1440, height: 900)),
            pixelSize: DesktopSize(width: 2880, height: 1800), scaleFactor: 2, isPrimary: true
        )
        let d2 = DisplayDescriptor(
            id: "2", name: "Studio",
            frame: DesktopRect(origin: DesktopPoint(x: 1440, y: 0), size: DesktopSize(width: 2560, height: 1440)),
            pixelSize: DesktopSize(width: 5120, height: 2880), scaleFactor: 2, isPrimary: false
        )
        vm.update(layout: DisplayLayout.computed(from: [d1, d2]))
        vm.markHostSelectedDisplay(id: "1")

        vm.beginDisplaySwitch(to: "2")
        XCTAssertTrue(vm.isSwitchingDisplay)
        XCTAssertEqual(vm.selectedDisplayID, "2")

        vm.completeDisplaySwitch(selectedID: "2")
        XCTAssertFalse(vm.isSwitchingDisplay)
        XCTAssertTrue(vm.firstFrameReceivedAfterSwitch)
        XCTAssertEqual(vm.hostSelectedDisplayID, "2")
        XCTAssertNil(vm.switchFailureReason)

        vm.beginDisplaySwitch(to: "1")
        vm.failDisplaySwitch(reason: "Rate limited", fallbackID: "2")
        XCTAssertFalse(vm.isSwitchingDisplay)
        XCTAssertEqual(vm.selectedDisplayID, "2")
        XCTAssertEqual(vm.hostSelectedDisplayID, "2")
        XCTAssertEqual(vm.switchFailureReason, "Rate limited")

        vm.clearSwitchFailure()
        XCTAssertNil(vm.switchFailureReason)

        vm.updateStreamConfiguration(DisplayStreamConfiguration(display: d2, streamWidth: 2560, streamHeight: 1440))
        XCTAssertTrue(vm.reconcileStreamFrameSize(DesktopSize(width: 1920, height: 1080)))
        XCTAssertEqual(vm.streamConfiguration?.streamWidth, 1920)
        XCTAssertEqual(vm.streamConfiguration?.streamHeight, 1080)

        vm.reset()
        XCTAssertNil(vm.layout)
        XCTAssertNil(vm.selectedDisplayID)
        XCTAssertNil(vm.hostSelectedDisplayID)
        XCTAssertNil(vm.streamConfiguration)
        XCTAssertFalse(vm.isSwitchingDisplay)
        XCTAssertNil(vm.switchFailureReason)
        XCTAssertNil(vm.switchStartTime)
        XCTAssertFalse(vm.firstFrameReceivedAfterSwitch)
        XCTAssertEqual(vm.viewMode, .unifiedDesktop)
    }

    // MARK: - DisplayMappingEngine Rotation

    func test180DegreeDisplayMapsTopLeftWithoutInversion() {
        let display = DisplayDescriptor(
            id: "r180", name: "Inverted",
            frame: DesktopRect(origin: .zero, size: DesktopSize(width: 1920, height: 1080)),
            pixelSize: DesktopSize(width: 1920, height: 1080),
            scaleFactor: 1,
            rotation: 180,
            isPrimary: true
        )
        let engine = DisplayMappingEngine(
            display: display,
            streamConfiguration: DisplayStreamConfiguration(display: display, streamWidth: 1920, streamHeight: 1080),
            viewSize: DesktopSize(width: 960, height: 540)
        )
        let rect = engine.contentRect
        let topLeft = engine.viewPointToDisplayLogical(DesktopPoint(x: rect.minX, y: rect.minY))
        XCTAssertNotNil(topLeft)
        XCTAssertEqual(topLeft!.x, 0, accuracy: 0.5)
        XCTAssertEqual(topLeft!.y, 0, accuracy: 0.5)
    }

    func testQuarterTurnViewDeltaMatchesPointDerivative() {
        for rotation in [90.0, 270.0] {
            let display = DisplayDescriptor(
                id: "r\(Int(rotation))", name: "Vertical",
                frame: DesktopRect(origin: .zero, size: DesktopSize(width: 1920, height: 1080)),
                pixelSize: DesktopSize(width: 1920, height: 1080),
                scaleFactor: 1,
                rotation: rotation,
                isPrimary: true
            )
            let engine = DisplayMappingEngine(
                display: display,
                streamConfiguration: DisplayStreamConfiguration(display: display, streamWidth: 1080, streamHeight: 1920),
                viewSize: DesktopSize(width: 400, height: 800)
            )
            let rect = engine.contentRect
            let start = DesktopPoint(x: rect.midX, y: rect.midY)
            let dx = 20.0
            let dy = 12.0
            let p1 = engine.viewPointToDisplayLogical(start)!
            let p2 = engine.viewPointToDisplayLogical(DesktopPoint(x: start.x + dx, y: start.y + dy))!
            let delta = engine.viewDeltaToDisplayDelta(dx: dx, dy: dy)
            XCTAssertEqual(delta.x, p2.x - p1.x, accuracy: 0.5, "rotation \(rotation) dx")
            XCTAssertEqual(delta.y, p2.y - p1.y, accuracy: 0.5, "rotation \(rotation) dy")
        }
    }

    // MARK: - VideoFrameReassembler Multi-Display

    func testFourConcurrentDisplaysReassembleWithoutEvictingEachOther() throws {
        let frames: [VideoFrameData] = (0..<4).map { id in
            VideoFrameData(
                codec: .hevc,
                data: Data(repeating: UInt8(0xA0 + id), count: 20_000),
                isKeyframe: true,
                presentationTimestamp: 1.0,
                width: 1920,
                height: 1080,
                sequenceNumber: 1,
                parameterSets: Data([0, 0, 0, 1, 0x40]),
                displayID: UInt8(id)
            )
        }
        let packets = frames.map { $0.wirePackets(maxPacketBytes: 2048) }
        let maxCount = packets.map(\.count).max() ?? 0
        let reassembler = VideoFrameReassembler()
        var decoded: [UInt8: Data] = [:]

        // Hold back the final packet of each frame so all 4 are simultaneously in flight.
        for index in 0..<(maxCount - 1) {
            for group in packets where index < group.count - 1 {
                _ = try reassembler.ingest(group[index])
            }
        }
        for group in packets {
            if let last = group.last, let frame = try reassembler.ingest(last) {
                decoded[frame.displayID] = frame.data
            }
        }
        XCTAssertEqual(Set(decoded.keys), [0, 1, 2, 3])
        for frame in frames {
            XCTAssertEqual(decoded[frame.displayID], frame.data)
        }
    }

    // MARK: - MultiDisplayRenderer

    @MainActor
    func testMultiDisplayRendererCapsAndPreservesPersistentRenderers() {
        let manager = MultiScreenMockSessionManager()
        let primary = VideoRendererViewModel(webRTCSessionManager: manager)
        let multi = MultiDisplayRenderer(webRTCSessionManager: manager, primary: primary)
        var keyframeRequests = 0
        multi.onNeedsKeyframe = { keyframeRequests += 1 }

        multi.setActive(count: 6, labels: [0: "Primary", 1: "Right", 2: "Left", 3: "Top"])
        XCTAssertEqual(multi.secondaryWireIDs, [1, 2, 3])
        XCTAssertEqual(primary.displayIDFilter, 0)
        XCTAssertEqual(multi.label(for: 1), "Right")
        XCTAssertEqual(keyframeRequests, 1)

        let wire1 = multi.renderer(for: 1)
        XCTAssertNotNil(wire1)
        XCTAssertTrue(multi.renderer(for: 0) === primary)

        multi.focus(1)
        XCTAssertEqual(multi.focusedWireID, 1)
        XCTAssertTrue(multi.focusedRenderer === wire1)
        XCTAssertTrue(multi.renderer(for: 1) === wire1)
        XCTAssertTrue(multi.renderer(for: 0) === primary)
        XCTAssertEqual(multi.secondaryWireIDs, [0, 2, 3])
        XCTAssertEqual(primary.displayIDFilter, 0)

        multi.stopAll()
        XCTAssertEqual(multi.focusedWireID, 0)
        XCTAssertTrue(multi.secondaryWireIDs.isEmpty)
        XCTAssertTrue(multi.displayLabels.isEmpty)
        XCTAssertNil(primary.displayIDFilter)
    }

    // MARK: - HostInputInjectionService Relative Confinement

    func testRelativePointerConfinementUsesActiveDisplayFrame() async throws {
        let d1 = DisplayDescriptor(
            id: "1", name: "Primary",
            frame: DesktopRect(origin: .zero, size: DesktopSize(width: 1440, height: 900)),
            pixelSize: DesktopSize(width: 2880, height: 1800), scaleFactor: 2, isPrimary: true
        )
        let d2 = DisplayDescriptor(
            id: "2", name: "Secondary",
            frame: DesktopRect(origin: DesktopPoint(x: 1440, y: 0), size: DesktopSize(width: 1920, height: 1080)),
            pixelSize: DesktopSize(width: 3840, height: 2160), scaleFactor: 2, isPrimary: false
        )
        let layout = DisplayLayout.computed(from: [d1, d2])
        let bridge = RecordingConfinementBridge()
        let service = HostInputInjectionService(
            bridge: bridge,
            accessibilityChecker: { true },
            layoutProvider: { layout },
            confinesPointerToLayout: { false }
        )

        try await service.inject(.pointerMove(PointerMoveCommand(location: DesktopPoint(x: 10, y: -5), displayID: "2", isAbsolute: false)))
        XCTAssertEqual(bridge.lastRelativeConfinement, d2.frame)

        try await service.inject(.pointerButton(PointerButtonCommand(button: .left, action: .click, location: nil, displayID: "2")))
        XCTAssertEqual(bridge.lastButtonConfinement, d2.frame)
    }

    // MARK: - HostInputCommandRouter Display Switch Rejections & SetActiveDisplays Lock Guard

    @MainActor
    func testRouterRejectsLockedAndRateLimitedSwitchesWithReplyAndBlocksMultiDisplayWhileLocked() async throws {
        let sessionManager = MultiScreenMockSessionManager()
        let router = HostInputCommandRouter(
            inputService: NoOpInputService(),
            webRTCSessionManager: sessionManager,
            eventLogStore: NoOpEventLogStore(),
            modeProvider: HostSessionModeController(mode: .fullControl)
        )
        let lockStateBox = LockedStateBox(.lockedOrLoginWindow)
        router.lockStateProvider = { lockStateBox.value }
        let switchCalls = CounterBox()
        router.onDisplaySwitchRequest = { _ in switchCalls.increment() }
        let multiCalls = CounterBox()
        router.onSetActiveDisplays = { _ in multiCalls.increment() }

        let sessionID = UUID()
        let deviceID = UUID()
        let token = ConnectionSecurity.tokenToHex(ConnectionSecurity.generateSessionToken())
        router.startListening(sessionID: sessionID, expectedSessionTokenHex: token)
        sessionManager.emit(try DataChannelEnvelope.controlAuth(ControlChannelAuthMessage(sessionID: sessionID, sessionToken: token)))

        // 1. Locked display switch -> rejected with DisplaySwitchResultMessage
        let lockedReq = DisplaySwitchRequestMessage(sessionID: sessionID, targetDisplayID: "2", senderDeviceID: deviceID)
        sessionManager.emit(try XCTUnwrap(try DataChannelEnvelope.displaySwitch(lockedReq).authenticated(using: token, counter: 1)))

        // 2. Locked SetActiveDisplays with 2 displays -> blocked
        let multiReq = SetActiveDisplaysMessage(sessionID: sessionID, displayIDs: ["1", "2"])
        sessionManager.emit(try XCTUnwrap(try DataChannelEnvelope.setActiveDisplays(multiReq).authenticated(using: token, counter: 2)))

        // 3. Locked SetActiveDisplays teardown (count == 1) -> allowed
        let singleReq = SetActiveDisplaysMessage(sessionID: sessionID, displayIDs: ["1"])
        sessionManager.emit(try XCTUnwrap(try DataChannelEnvelope.setActiveDisplays(singleReq).authenticated(using: token, counter: 3)))

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(switchCalls.value, 0)
        XCTAssertEqual(multiCalls.value, 1, "only teardown request should pass while locked")
        let lockedReply = sessionManager.snapshotSent()
            .filter { $0.kind == .displaySwitch }
            .compactMap { try? $0.decodeDisplaySwitchResult() }
            .first
        XCTAssertEqual(lockedReply?.status, .rejected)
        XCTAssertEqual(lockedReply?.selectedDisplayID, "2")

        // 4. Unlocked rapid switches -> first passes, second replies .rejected
        lockStateBox.value = .unlockedActiveSession
        sessionManager.emit(try XCTUnwrap(try DataChannelEnvelope.displaySwitch(lockedReq).authenticated(using: token, counter: 4)))
        sessionManager.emit(try XCTUnwrap(try DataChannelEnvelope.displaySwitch(lockedReq).authenticated(using: token, counter: 5)))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(switchCalls.value, 1)
        let results = sessionManager.snapshotSent()
            .filter { $0.kind == .displaySwitch }
            .compactMap { try? $0.decodeDisplaySwitchResult() }
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.status == .rejected })

        router.stopListening()
    }

    // MARK: - RFB Multi-Screen

    @MainActor
    func testRFBScreenDisplayTitleAndSelectScreenPointerRecenter() {
        let primary = RFBScreen(id: 1, x: 0, y: 0, width: 1440, height: 900)
        let secondary = RFBScreen(id: 2, x: 1440, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(primary.displayTitle(index: 0), "Display 1 (Primary) · 1440×900")
        XCTAssertEqual(secondary.displayTitle(index: 1), "Display 2 · 1920×1080")

        let session = RFBClientSession()
        session.applyDesktopLayoutForTesting(size: CGSize(width: 3360, height: 1080), screens: [primary, secondary])
        session.selectScreen(2)
        XCTAssertEqual(session.visibleDesktopRect, CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        XCTAssertTrue(session.visibleDesktopRect.contains(session.pointerPosition))
    }
}

private final class LockedStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: HostLockState
    var value: HostLockState {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
    init(_ value: HostLockState) { _value = value }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return _value }
    func increment() { lock.lock(); _value += 1; lock.unlock() }
}

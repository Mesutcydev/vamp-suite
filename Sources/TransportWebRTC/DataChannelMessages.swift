import Foundation
import CryptoKit
import SharedModels
import SharedProtocol

// MARK: - Data Channel Message Kind

public enum DataChannelMessageKind: String, Codable, Hashable, Sendable {
    case controlAuth
    case inputCommand
    case shortcutCommand
    case ping
    case pong
    case hostStatus
    case displayLayout
    case displayConfigurationChanged
    case displaySwitch
    case cursorState
    case chatMessage
    case fileTransfer
    case error
    /// Sent by the client to request a quality preset change mid-session.
    case qualityAdjust
    /// Client → host: the ordered set of displays to stream simultaneously (multi-monitor).
    case setActiveDisplays
    /// Sent by the client when the decoder is stuck (bytes arriving but no keyframe
    /// received).  The host responds by immediately forcing an IDR frame.
    case requestKeyframe
    /// Sent by the client to unlock the Mac when it is at the lock/login screen.
    /// The host injects the password via HID event tap, then presses Return.
    case unlockPassword
    /// Audio frame sent from the Mac host to the Mac client.
    /// Payload is an AudioFrameMessage with AAC-LC compressed audio.
    case audioFrame
    /// Pushes clipboard plaintext between host and client (bidirectional).
    case clipboardSync
    /// Sent by client to request the host push its current clipboard.
    case clipboardRequest
    /// Client → host: open a new PTY-backed shell.
    case terminalOpen
    /// Host → client: the PTY was created and is ready for input.
    case terminalReady
    /// Client → host: stdin bytes for an open terminal.
    case terminalInput
    /// Host → client: stdout/stderr bytes from an open terminal.
    case terminalOutput
    /// Client → host: PTY window size change (cols/rows).
    case terminalResize
    /// Either side: tear-down notice for a terminal (host includes exit code).
    case terminalClose
    /// Client → host: request the host's cached developer workspaces.
    case workspaceListRequest
    /// Host → client: discovered workspaces and safe browse roots.
    case workspaceListResponse
    /// Client → host: list child directories under a validated browse path.
    case workspaceDirectoryRequest
    /// Host → client: directory entries for a validated browse path.
    case workspaceDirectoryResponse
    /// Client → host: ask the Mac owner to expose another folder.
    case workspaceAccessRequest
    /// Host → client: result of the native Mac folder chooser.
    case workspaceAccessResponse
    /// Host → client: a semantic agent task-plan mutation. This is kept
    /// separate from terminalOutput so VT repaint bytes cannot become Chat
    /// tasks by accident.
    case taskPlanEvent
    /// Client → host: submit one semantic Chat prompt to a provider runner.
    case agentPrompt
    /// Host → client: provider-native semantic output for Chat/task cards.
    case providerSemanticEvent
    /// Client → host: bring the host GUI window (or a named running app) to
    /// the front for a Control Room agent/terminal entry.
    case agentWindowFocusRequest
    /// Client → host: resumable-session sync — replay journaled semantic
    /// events after the given sequence and send the current snapshot.
    case sessionSyncRequest
    /// Host → client: authoritative current session state (step D).
    case sessionSnapshot
    /// Host → client: one replayed journal event (step D).
    case sessionSyncEvent
    /// App Streaming registry: client → host request, host → client snapshot.
    case applicationList
    /// App Streaming target control: client → host switch request, host → client
    /// result (also unsolicited on window loss). Reuses the live retarget path.
    case streamTargetSwitch
    /// App Streaming quit: client → host request, host → client result.
    case applicationClose
    /// Host → client: confirms receipt/application of a clipboard sync payload.
    case clipboardAck
    /// Virtual Seamless Display profile change: client → host request, host → client result.
    case virtualDisplayProfile

    /// One source of truth for the control-channel authentication contract.
    /// Any kind that can inject input, change host state, read/write host data,
    /// or operate a PTY must be MACed after the session handshake.
    public var requiresControlChannelAuthentication: Bool {
        switch self {
        case .inputCommand, .shortcutCommand, .chatMessage, .qualityAdjust, .fileTransfer,
             .displaySwitch, .setActiveDisplays, .requestKeyframe,
             .unlockPassword, .clipboardSync, .clipboardRequest, .clipboardAck,
             .virtualDisplayProfile,
             .terminalOpen, .terminalReady, .terminalInput, .terminalOutput,
             .terminalResize, .terminalClose, .workspaceListRequest,
             .workspaceListResponse, .workspaceDirectoryRequest,
             .workspaceDirectoryResponse, .workspaceAccessRequest,
             .workspaceAccessResponse, .taskPlanEvent, .agentPrompt,
             .providerSemanticEvent, .agentWindowFocusRequest, .sessionSyncRequest, .sessionSnapshot,
             .sessionSyncEvent, .applicationList, .streamTargetSwitch, .applicationClose:
            return true
        default:
            return false
        }
    }
}

// MARK: - Control Channel Auth Direction

/// Identifies the sender→recipient direction bound into v2 control-channel MACs
/// so a reflected message cannot be replayed back in the opposite direction.
public enum ControlChannelAuthDirection: UInt8, Codable, Hashable, Sendable {
    case clientToHost = 1
    case hostToClient = 2
}

// MARK: - Data Channel Envelope

/// Typed envelope for all messages sent over the WebRTC data channel.
/// Each message is JSON-encoded with a kind discriminator, optional session ID, and a payload.
public struct DataChannelEnvelope: Codable, Hashable, Sendable {
    public var kind: DataChannelMessageKind
    public var sessionID: UUID?
    public var timestamp: Date
    public var payload: Data
    public var authCounter: UInt64?
    public var authNonce: Data?
    public var authTag: Data?
    /// Authentication transcript version: `nil` or `1` for legacy v1 peers,
    /// `2` for direction-tagged, length-prefixed, fixed-millisecond v2 MACs.
    public var authVersion: UInt8?

    public init(
        kind: DataChannelMessageKind,
        sessionID: UUID? = nil,
        timestamp: Date = Date(),
        payload: Data,
        authCounter: UInt64? = nil,
        authNonce: Data? = nil,
        authTag: Data? = nil,
        authVersion: UInt8? = nil
    ) {
        self.kind = kind
        self.sessionID = sessionID
        self.timestamp = timestamp
        self.payload = payload
        self.authCounter = authCounter
        self.authNonce = authNonce
        self.authTag = authTag
        self.authVersion = authVersion
    }
}

// MARK: - Encoding Helpers

extension DataChannelEnvelope {
    /// Per-call encoder — JSONEncoder is not thread-safe and must not be shared.
    private static func makeEncoder() -> JSONEncoder { JSONEncoder() }

    public static func inputCommand(_ message: InputCommandMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .inputCommand,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func shortcutCommand(_ message: ShortcutCommandMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .shortcutCommand,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func controlAuth(_ message: ControlChannelAuthMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .controlAuth,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func ping(_ message: PingMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .ping,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func pong(_ message: PongMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .pong,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func hostStatus(_ message: HostStatusMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .hostStatus,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func displayLayout(_ message: DisplayLayoutMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .displayLayout,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func displayConfigurationChanged(_ message: DisplayConfigurationChangedMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .displayConfigurationChanged,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func cursorState(_ message: CursorStateMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .cursorState,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func displaySwitch(_ message: DisplaySwitchRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .displaySwitch,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func displaySwitchResult(_ message: DisplaySwitchResultMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .displaySwitch,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func applicationListRequest(_ message: ApplicationListRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .applicationList,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func applicationListSnapshot(_ message: ApplicationListSnapshotMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .applicationList,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func streamTargetSwitch(_ message: StreamTargetSwitchRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .streamTargetSwitch,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func streamTargetSwitchResult(_ message: StreamTargetSwitchResultMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .streamTargetSwitch,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func applicationCloseRequest(_ message: ApplicationCloseRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .applicationClose,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func applicationCloseResult(_ message: ApplicationCloseResultMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .applicationClose,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func chatMessage(_ message: SessionChatMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .chatMessage,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func fileTransfer(_ message: FileTransferMessage, sessionID: UUID) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .fileTransfer,
            sessionID: sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func error(_ message: ErrorMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .error,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func qualityAdjust(_ message: QualityAdjustMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .qualityAdjust,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func setActiveDisplays(_ message: SetActiveDisplaysMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .setActiveDisplays,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func requestKeyframe(sessionID: UUID) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .requestKeyframe,
            sessionID: sessionID,
            payload: try makeEncoder().encode(["sessionID": sessionID.uuidString])
        )
    }

    public static func unlockPassword(_ message: UnlockPasswordMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .unlockPassword,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func audioFrame(_ message: AudioFrameMessage, sessionID: UUID) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .audioFrame,
            sessionID: sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func clipboardSync(_ message: ClipboardSyncMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .clipboardSync,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func clipboardRequest(_ message: ClipboardRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .clipboardRequest,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func terminalOpen(_ message: TerminalOpenMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .terminalOpen,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func terminalReady(_ message: TerminalReadyMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .terminalReady,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func terminalInput(_ message: TerminalInputMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .terminalInput,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func terminalOutput(_ message: TerminalOutputMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .terminalOutput,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func terminalResize(_ message: TerminalResizeMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .terminalResize,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func terminalClose(_ message: TerminalCloseMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .terminalClose,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func workspaceListRequest(_ message: WorkspaceListRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .workspaceListRequest,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func workspaceListResponse(_ message: WorkspaceListResponseMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .workspaceListResponse,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func workspaceDirectoryRequest(_ message: WorkspaceDirectoryRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .workspaceDirectoryRequest,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func workspaceDirectoryResponse(_ message: WorkspaceDirectoryResponseMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .workspaceDirectoryResponse,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func workspaceAccessRequest(_ message: WorkspaceAccessRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .workspaceAccessRequest,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func workspaceAccessResponse(_ message: WorkspaceAccessResponseMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .workspaceAccessResponse,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func taskPlanEvent(_ message: SessionTaskEventMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .taskPlanEvent,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func agentPrompt(_ message: AgentPromptMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .agentPrompt,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func providerSemanticEvent(_ message: ProviderSemanticEventMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .providerSemanticEvent,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func agentWindowFocusRequest(_ message: AgentWindowFocusRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .agentWindowFocusRequest,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func sessionSyncRequest(_ message: SessionSyncRequestMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .sessionSyncRequest,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func sessionSnapshot(_ message: SessionSnapshotMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .sessionSnapshot,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func sessionSyncEvent(_ message: SessionSyncEventMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .sessionSyncEvent,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func clipboardAck(_ message: ClipboardAckMessage) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .clipboardAck,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func virtualDisplayProfileRequest(_ message: VirtualDisplayProfileRequest) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .virtualDisplayProfile,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }

    public static func virtualDisplayProfileResult(_ message: VirtualDisplayProfileResult) throws -> DataChannelEnvelope {
        DataChannelEnvelope(
            kind: .virtualDisplayProfile,
            sessionID: message.sessionID,
            payload: try makeEncoder().encode(message)
        )
    }
}

// MARK: - Decoding Helpers

extension DataChannelEnvelope {
    /// Per-call decoder — JSONDecoder is not thread-safe and must not be shared.
    private static func makeDecoder() -> JSONDecoder { JSONDecoder() }

    public func decodeClipboardAck() throws -> ClipboardAckMessage {
        try Self.makeDecoder().decode(ClipboardAckMessage.self, from: payload)
    }

    public func decodeVirtualDisplayProfileRequest() throws -> VirtualDisplayProfileRequest {
        try Self.makeDecoder().decode(VirtualDisplayProfileRequest.self, from: payload)
    }

    public func decodeVirtualDisplayProfileResult() throws -> VirtualDisplayProfileResult {
        try Self.makeDecoder().decode(VirtualDisplayProfileResult.self, from: payload)
    }

    public func decodeInputCommand() throws -> InputCommandMessage {
        try Self.makeDecoder().decode(InputCommandMessage.self, from: payload)
    }

    public func decodeControlAuth() throws -> ControlChannelAuthMessage {
        try Self.makeDecoder().decode(ControlChannelAuthMessage.self, from: payload)
    }

    public func decodeShortcutCommand() throws -> ShortcutCommandMessage {
        try Self.makeDecoder().decode(ShortcutCommandMessage.self, from: payload)
    }

    public func decodePing() throws -> PingMessage {
        try Self.makeDecoder().decode(PingMessage.self, from: payload)
    }

    public func decodePong() throws -> PongMessage {
        try Self.makeDecoder().decode(PongMessage.self, from: payload)
    }

    public func decodeHostStatus() throws -> HostStatusMessage {
        try Self.makeDecoder().decode(HostStatusMessage.self, from: payload)
    }

    public func decodeDisplayLayout() throws -> DisplayLayoutMessage {
        try Self.makeDecoder().decode(DisplayLayoutMessage.self, from: payload)
    }

    public func decodeDisplayConfigurationChanged() throws -> DisplayConfigurationChangedMessage {
        try Self.makeDecoder().decode(DisplayConfigurationChangedMessage.self, from: payload)
    }

    public func decodeCursorState() throws -> CursorStateMessage {
        try Self.makeDecoder().decode(CursorStateMessage.self, from: payload)
    }

    public func decodeDisplaySwitchRequest() throws -> DisplaySwitchRequestMessage {
        try Self.makeDecoder().decode(DisplaySwitchRequestMessage.self, from: payload)
    }

    public func decodeDisplaySwitchResult() throws -> DisplaySwitchResultMessage {
        try Self.makeDecoder().decode(DisplaySwitchResultMessage.self, from: payload)
    }

    public func decodeApplicationListRequest() throws -> ApplicationListRequestMessage {
        try Self.makeDecoder().decode(ApplicationListRequestMessage.self, from: payload)
    }

    public func decodeApplicationListSnapshot() throws -> ApplicationListSnapshotMessage {
        try Self.makeDecoder().decode(ApplicationListSnapshotMessage.self, from: payload)
    }

    public func decodeStreamTargetSwitchRequest() throws -> StreamTargetSwitchRequestMessage {
        try Self.makeDecoder().decode(StreamTargetSwitchRequestMessage.self, from: payload)
    }

    public func decodeStreamTargetSwitchResult() throws -> StreamTargetSwitchResultMessage {
        try Self.makeDecoder().decode(StreamTargetSwitchResultMessage.self, from: payload)
    }

    public func decodeApplicationCloseRequest() throws -> ApplicationCloseRequestMessage {
        try Self.makeDecoder().decode(ApplicationCloseRequestMessage.self, from: payload)
    }

    public func decodeApplicationCloseResult() throws -> ApplicationCloseResultMessage {
        try Self.makeDecoder().decode(ApplicationCloseResultMessage.self, from: payload)
    }

    public func decodeChatMessage() throws -> SessionChatMessage {
        try Self.makeDecoder().decode(SessionChatMessage.self, from: payload)
    }

    public func decodeFileTransfer() throws -> FileTransferMessage {
        try Self.makeDecoder().decode(FileTransferMessage.self, from: payload)
    }

    public func decodeError() throws -> ErrorMessage {
        try Self.makeDecoder().decode(ErrorMessage.self, from: payload)
    }

    public func decodeQualityAdjust() throws -> QualityAdjustMessage {
        try Self.makeDecoder().decode(QualityAdjustMessage.self, from: payload)
    }

    public func decodeSetActiveDisplays() throws -> SetActiveDisplaysMessage {
        try Self.makeDecoder().decode(SetActiveDisplaysMessage.self, from: payload)
    }

    public func decodeUnlockPassword() throws -> UnlockPasswordMessage {
        try Self.makeDecoder().decode(UnlockPasswordMessage.self, from: payload)
    }

    public func decodeAudioFrame() throws -> AudioFrameMessage {
        try Self.makeDecoder().decode(AudioFrameMessage.self, from: payload)
    }

    public func decodeClipboardSync() throws -> ClipboardSyncMessage {
        try Self.makeDecoder().decode(ClipboardSyncMessage.self, from: payload)
    }

    public func decodeClipboardRequest() throws -> ClipboardRequestMessage {
        try Self.makeDecoder().decode(ClipboardRequestMessage.self, from: payload)
    }

    public func decodeTerminalOpen() throws -> TerminalOpenMessage {
        try Self.makeDecoder().decode(TerminalOpenMessage.self, from: payload)
    }

    public func decodeTerminalReady() throws -> TerminalReadyMessage {
        try Self.makeDecoder().decode(TerminalReadyMessage.self, from: payload)
    }

    public func decodeTerminalInput() throws -> TerminalInputMessage {
        try Self.makeDecoder().decode(TerminalInputMessage.self, from: payload)
    }

    public func decodeTerminalOutput() throws -> TerminalOutputMessage {
        try Self.makeDecoder().decode(TerminalOutputMessage.self, from: payload)
    }

    public func decodeTerminalResize() throws -> TerminalResizeMessage {
        try Self.makeDecoder().decode(TerminalResizeMessage.self, from: payload)
    }

    public func decodeTerminalClose() throws -> TerminalCloseMessage {
        try Self.makeDecoder().decode(TerminalCloseMessage.self, from: payload)
    }

    public func decodeAgentPrompt() throws -> AgentPromptMessage {
        try Self.makeDecoder().decode(AgentPromptMessage.self, from: payload)
    }

    public func decodeProviderSemanticEvent() throws -> ProviderSemanticEventMessage {
        try Self.makeDecoder().decode(ProviderSemanticEventMessage.self, from: payload)
    }

    public func decodeAgentWindowFocusRequest() throws -> AgentWindowFocusRequestMessage {
        try Self.makeDecoder().decode(AgentWindowFocusRequestMessage.self, from: payload)
    }

    public func decodeSessionSyncRequest() throws -> SessionSyncRequestMessage {
        try Self.makeDecoder().decode(SessionSyncRequestMessage.self, from: payload)
    }

    public func decodeSessionSnapshot() throws -> SessionSnapshotMessage {
        try Self.makeDecoder().decode(SessionSnapshotMessage.self, from: payload)
    }

    public func decodeSessionSyncEvent() throws -> SessionSyncEventMessage {
        try Self.makeDecoder().decode(SessionSyncEventMessage.self, from: payload)
    }

    public func decodeWorkspaceListRequest() throws -> WorkspaceListRequestMessage {
        try Self.makeDecoder().decode(WorkspaceListRequestMessage.self, from: payload)
    }

    public func decodeWorkspaceListResponse() throws -> WorkspaceListResponseMessage {
        try Self.makeDecoder().decode(WorkspaceListResponseMessage.self, from: payload)
    }

    public func decodeWorkspaceDirectoryRequest() throws -> WorkspaceDirectoryRequestMessage {
        try Self.makeDecoder().decode(WorkspaceDirectoryRequestMessage.self, from: payload)
    }

    public func decodeWorkspaceDirectoryResponse() throws -> WorkspaceDirectoryResponseMessage {
        try Self.makeDecoder().decode(WorkspaceDirectoryResponseMessage.self, from: payload)
    }

    public func decodeWorkspaceAccessRequest() throws -> WorkspaceAccessRequestMessage {
        try Self.makeDecoder().decode(WorkspaceAccessRequestMessage.self, from: payload)
    }

    public func decodeWorkspaceAccessResponse() throws -> WorkspaceAccessResponseMessage {
        try Self.makeDecoder().decode(WorkspaceAccessResponseMessage.self, from: payload)
    }

    public func decodeTaskPlanEvent() throws -> SessionTaskEventMessage {
        try Self.makeDecoder().decode(SessionTaskEventMessage.self, from: payload)
    }
}

// MARK: - Wire Encoding

extension DataChannelEnvelope {
    /// 1 MB hard cap. A normal input command is < 512 bytes; video frames travel the
    /// video channel, not here. Anything larger is almost certainly malformed or malicious.
    public static let maxWirePayloadBytes = 1_048_576

    /// Anti-replay window. Envelopes older than this are silently dropped.
    public static let maxTimestampAgeSeconds: TimeInterval = 30

    /// Forward-clock tolerance. Envelopes whose timestamp is this far in the future
    /// are also dropped (clock-skew guard).
    public static let maxTimestampFutureSeconds: TimeInterval = 5
    public static let maxCounterGap: UInt64 = 10_000

    /// Encode the entire envelope to JSON data for sending over the data channel.
    public func wireEncode() throws -> Data {
        try Self.makeEncoder().encode(self)
    }

    /// Decode an envelope from JSON data received over the data channel.
    /// Throws if the payload exceeds `maxWirePayloadBytes`.
    public static func wireDecode(_ data: Data) throws -> DataChannelEnvelope {
        guard data.count <= maxWirePayloadBytes else {
            throw DataChannelEnvelopeError.oversizedPayload(actual: data.count, limit: maxWirePayloadBytes)
        }
        return try makeDecoder().decode(DataChannelEnvelope.self, from: data)
    }

    /// Returns true if the envelope timestamp is within the acceptable freshness window.
    /// Use this in command handlers to drop replayed or stale packets.
    public var hasAcceptableTimestamp: Bool {
        let age = Date().timeIntervalSince(timestamp)
        return age >= -Self.maxTimestampFutureSeconds && age <= Self.maxTimestampAgeSeconds
    }

    public func authenticated(using sessionTokenHex: String, counter: UInt64) -> DataChannelEnvelope? {
        guard let token = Self.tokenFromHex(sessionTokenHex) else { return nil }
        let key = SymmetricKey(data: token)
        let nonceData = Self.generateAuthNonce()

        var envelope = self
        envelope.authCounter = counter
        envelope.authNonce = nonceData
        envelope.authVersion = nil
        envelope.authTag = nil
        let mac = HMAC<SHA256>.authenticationCode(for: envelope.authenticatedBytes(), using: key)
        envelope.authTag = Data(mac)
        return envelope
    }

    /// Produces a v2 direction-tagged, length-prefixed, fixed-millisecond HMAC-SHA256
    /// authenticated envelope.
    public func authenticatedV2(
        using sessionTokenHex: String,
        counter: UInt64,
        direction: ControlChannelAuthDirection
    ) -> DataChannelEnvelope? {
        guard let token = Self.tokenFromHex(sessionTokenHex) else { return nil }
        let key = SymmetricKey(data: token)
        let nonceData = Self.generateAuthNonce()

        var envelope = self
        envelope.authCounter = counter
        envelope.authNonce = nonceData
        envelope.authVersion = 2
        envelope.authTag = nil
        guard let transcript = envelope.validatedAuthenticatedBytesV2(direction: direction) else {
            return nil
        }
        let mac = HMAC<SHA256>.authenticationCode(
            for: transcript,
            using: key
        )
        envelope.authTag = Data(mac)
        return envelope
    }

    /// Validates the envelope's MAC.
    /// - When `requireV2 == true`: rejects v1, omitted `authVersion`, or any non-v2 version.
    /// - When `authVersion == 2`: strictly verifies against `authenticatedBytesV2(direction:)`
    ///   without falling back to v1. If `expectedDirection` is supplied, only that direction
    ///   is accepted (blocking reflection attacks).
    /// - When `authVersion == nil` or `1` (and `requireV2 == false`): verifies against the legacy
    ///   v1 transcript so v1 peers and existing tests remain compatible.
    public func hasValidAuthentication(
        sessionTokenHex: String,
        expectedDirection: ControlChannelAuthDirection? = nil,
        requireV2: Bool = false
    ) -> Bool {
        guard let counter = authCounter,
              let nonce = authNonce,
              let tag = authTag,
              let token = Self.tokenFromHex(sessionTokenHex),
              nonce.count == 12,
              tag.count == 32,
              counter > 0 else {
            return false
        }
        if requireV2 && authVersion != 2 {
            return false
        }
        let key = SymmetricKey(data: token)
        var unsigned = self
        unsigned.authTag = nil

        if let version = authVersion {
            switch version {
            case 2:
                if let expectedDirection {
                    guard let transcript = unsigned.validatedAuthenticatedBytesV2(direction: expectedDirection) else {
                        return false
                    }
                    let expected = HMAC<SHA256>.authenticationCode(
                        for: transcript,
                        using: key
                    )
                    return Self.constantTimeEqual(Data(expected), tag)
                }
                guard let c2hTranscript = unsigned.validatedAuthenticatedBytesV2(direction: .clientToHost),
                      let h2cTranscript = unsigned.validatedAuthenticatedBytesV2(direction: .hostToClient) else {
                    return false
                }
                let c2h = HMAC<SHA256>.authenticationCode(
                    for: c2hTranscript,
                    using: key
                )
                if Self.constantTimeEqual(Data(c2h), tag) { return true }
                let h2c = HMAC<SHA256>.authenticationCode(
                    for: h2cTranscript,
                    using: key
                )
                return Self.constantTimeEqual(Data(h2c), tag)
            case 1:
                break
            default:
                return false
            }
        }

        let expected = HMAC<SHA256>.authenticationCode(for: unsigned.authenticatedBytes(), using: key)
        return Self.constantTimeEqual(Data(expected), tag)
    }

    private static let authV2Domain = Data("vamp-control-auth-v2".utf8)

    /// Safely converts a `Date` to integer milliseconds since 1970 without trapping on NaN,
    /// infinity, or extreme finite values outside the representable `Int64` range.
    static func safeTimestampMilliseconds(_ timestamp: Date) -> Int64? {
        let seconds = timestamp.timeIntervalSince1970
        guard seconds.isFinite else { return nil }
        let millis = seconds * 1000.0
        guard millis.isFinite else { return nil }
        return Int64(exactly: millis.rounded())
    }

    func validatedAuthenticatedBytesV2(direction: ControlChannelAuthDirection) -> Data? {
        guard let timestampMs = Self.safeTimestampMilliseconds(timestamp) else {
            return nil
        }
        return buildAuthenticatedBytesV2(direction: direction, timestampMs: timestampMs)
    }

    /// Canonical v2 MAC transcript: domain-separated, direction-tagged, fixed integer-millisecond
    /// timestamp, and big-endian length-prefixed variable fields so no two distinct field splits
    /// can ever produce identical authenticated bytes.
    public func authenticatedBytesV2(direction: ControlChannelAuthDirection) -> Data {
        let timestampMs = Self.safeTimestampMilliseconds(timestamp) ?? 0
        return buildAuthenticatedBytesV2(direction: direction, timestampMs: timestampMs)
    }

    private func buildAuthenticatedBytesV2(
        direction: ControlChannelAuthDirection,
        timestampMs: Int64
    ) -> Data {
        var material = Data()
        material.append(Self.authV2Domain)
        material.append(direction.rawValue)

        var tsBE = timestampMs.bigEndian
        withUnsafeBytes(of: &tsBE) { material.append(contentsOf: $0) }

        Self.appendLengthPrefixed(Data(kind.rawValue.utf8), to: &material)
        Self.appendLengthPrefixed(
            sessionID.map { Data($0.uuidString.utf8) } ?? Data(),
            to: &material
        )
        Self.appendLengthPrefixed(payload, to: &material)

        var counterBE = (authCounter ?? 0).bigEndian
        withUnsafeBytes(of: &counterBE) { material.append(contentsOf: $0) }

        Self.appendLengthPrefixed(authNonce ?? Data(), to: &material)
        return material
    }

    private static func appendLengthPrefixed(_ field: Data, to buffer: inout Data) {
        var lengthBE = UInt32(field.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { buffer.append(contentsOf: $0) }
        buffer.append(field)
    }

    static func generateAuthNonce() -> Data {
        var nonce = [UInt8](repeating: 0, count: 12)
        if SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in nonce.indices {
                nonce[index] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return Data(nonce)
    }

    private func authenticatedBytes() -> Data {
        var material = Data()
        material.append(kind.rawValue.data(using: .utf8) ?? Data())
        if let sessionID {
            material.append(sessionID.uuidString.data(using: .utf8) ?? Data())
        }
        material.append(String(timestamp.timeIntervalSince1970).data(using: .utf8) ?? Data())
        material.append(payload)
        if let authCounter {
            material.append(String(authCounter).data(using: .utf8) ?? Data())
        }
        if let authNonce {
            material.append(authNonce)
        }
        return material
    }

    static func tokenFromHex(_ hex: String) -> Data? {
        let normalized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              normalized.count.isMultiple(of: 2),
              normalized.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }

        var bytes = [UInt8]()
        bytes.reserveCapacity(normalized.count / 2)

        var index = normalized.startIndex
        while index < normalized.endIndex {
            let next = normalized.index(index, offsetBy: 2)
            let byteString = normalized[index..<next]
            guard let byte = UInt8(byteString, radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = next
        }

        return Data(bytes)
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }
}

public enum DataChannelEnvelopeError: Error, LocalizedError {
    case oversizedPayload(actual: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .oversizedPayload(let actual, let limit):
            return "Data channel payload \(actual) bytes exceeds \(limit)-byte limit"
        }
    }
}

// MARK: - Vamp Wire v2 Binary Hot-Path Framing

/// Negotiated Vamp Wire v2 binary hot-path frame tags.
/// Used only when both peers negotiate binary framing (`usesBinaryHotPathFraming == true`);
/// v1 peers continue receiving JSON `DataChannelEnvelope`s on channel tag `0x00`.
public enum BinaryHotPathTag: UInt8, Sendable, Hashable, CaseIterable {
    case audio = 0x04
    case input = 0x05
    case fileChunk = 0x06

    public var channelLabel: String {
        switch self {
        case .audio: return "binary-audio"
        case .input: return "binary-input"
        case .fileChunk: return "binary-file-chunk"
        }
    }

    public init?(channelLabel: String) {
        switch channelLabel {
        case "binary-audio": self = .audio
        case "binary-input": self = .input
        case "binary-file-chunk": self = .fileChunk
        default: return nil
        }
    }
}

/// Optional transport capability allowing `WebRTCSessionManager` to send and receive
/// Vamp Wire v2 binary hot-path frames (`0x04` audio, `0x05` input, `0x06` file chunk)
/// directly over multiplexed TCP or QUIC transports without JSON/base64 overhead.
public protocol BinaryHotPathTransporting: AnyObject {
    func sendBinaryHotPathFrame(tag: BinaryHotPathTag, payload: Data) -> Bool
    func setBinaryHotPathHandler(_ handler: (@Sendable (BinaryHotPathTag, Data) -> Void)?)
}

public enum BinaryHotPathError: Error, LocalizedError, Sendable {
    case truncated
    case unsupportedVersion(UInt8)
    case invalidField(String)
    case oversizedPayload(actual: Int, limit: Int)
    case unexpectedMessageKind

    public var errorDescription: String? {
        switch self {
        case .truncated: return "Binary hot-path frame is truncated."
        case .unsupportedVersion(let v): return "Unsupported binary hot-path frame version \(v)."
        case .invalidField(let detail): return "Invalid binary hot-path field: \(detail)."
        case .oversizedPayload(let actual, let limit):
            return "Binary hot-path payload \(actual) bytes exceeds \(limit)-byte limit."
        case .unexpectedMessageKind: return "Envelope kind is not eligible for this binary hot-path tag."
        }
    }
}

/// Decoded binary `0x06` file-chunk frame carrying raw chunk bytes (zero base64)
/// alongside optional transport authentication metadata.
public struct BinaryFileChunkFrame: Sendable, Hashable {
    public var chunk: FileTransferChunkMessage
    public var sessionID: UUID?
    public var timestamp: Date
    public var authCounter: UInt64?
    public var authNonce: Data?
    public var authTag: Data?
    public var authVersion: UInt8?
    /// Canonical authenticated body bytes (metadata JSON + raw chunk bytes) covered by `authTag`.
    let authenticatedBody: Data
}

/// Binary encode/decode helpers for Vamp Wire v2 hot-path tags:
/// - `0x04` Audio (`AudioFrameMessage` with raw compressed audio bytes)
/// - `0x05` Input (`DataChannelEnvelope` with `.inputCommand` payload + auth metadata)
/// - `0x06` File chunk (`FileTransferChunkMessage` with raw chunk bytes + auth metadata)
public enum BinaryHotPathCodec {
    public static let wireVersion: UInt8 = 1
    public static let maxFrameBytes: Int = DataChannelEnvelope.maxWirePayloadBytes

    private static let flagHasSessionID: UInt8 = 1 << 0
    private static let flagHasAuth: UInt8 = 1 << 1
    private static let flagIsAuthV2: UInt8 = 1 << 2
    private static let fileChunkAuthDomain = Data("vamp-binary-file-chunk-v2".utf8)

    private struct FileChunkHeaderMetadata: Codable, Sendable {
        var transferID: UUID
        var sessionID: UUID
        var senderDeviceID: UUID
        var fileName: String
        var sanitizedFileName: String
        var fileSize: Int64
        var checksum: String
        var createdAt: Date
        var chunkIndex: Int
        var totalChunks: Int
        var byteOffset: Int64
        var chunkChecksum: String
    }

    // MARK: 0x04 Audio

    public static func encodeAudioFrame(_ message: AudioFrameMessage, sessionID: UUID?) throws -> Data {
        let codecBytes = Data(message.codec.utf8)
        guard codecBytes.count <= Int(UInt8.max) else {
            throw BinaryHotPathError.invalidField("codec name exceeds 255 bytes")
        }
        guard message.channelCount >= 0, message.channelCount <= Int(UInt16.max) else {
            throw BinaryHotPathError.invalidField("channelCount out of bounds")
        }
        let estimated = 2 + (sessionID != nil ? 16 : 0) + 8 + 8 + 8 + 2 + 1 + codecBytes.count + 4 + message.audioData.count
        guard estimated <= maxFrameBytes else {
            throw BinaryHotPathError.oversizedPayload(actual: estimated, limit: maxFrameBytes)
        }

        var out = Data(capacity: estimated)
        out.append(wireVersion)
        out.append(sessionID != nil ? flagHasSessionID : 0)
        if let sessionID { appendUUID(sessionID, to: &out) }
        appendBE(message.frameID, to: &out)
        appendBE(message.sampleTime.bitPattern, to: &out)
        appendBE(message.sampleRate.bitPattern, to: &out)
        appendBE(UInt16(message.channelCount), to: &out)
        out.append(UInt8(codecBytes.count))
        out.append(codecBytes)
        appendBE(UInt32(message.audioData.count), to: &out)
        out.append(message.audioData)
        return out
    }

    public static func decodeAudioFrame(_ data: Data) throws -> (message: AudioFrameMessage, sessionID: UUID?) {
        guard data.count <= maxFrameBytes else {
            throw BinaryHotPathError.oversizedPayload(actual: data.count, limit: maxFrameBytes)
        }
        var cursor = BinaryCursor(data: data)
        let version = try cursor.readUInt8()
        guard version == wireVersion else { throw BinaryHotPathError.unsupportedVersion(version) }
        let flags = try cursor.readUInt8()
        let sessionID = (flags & flagHasSessionID) != 0 ? try cursor.readUUID() : nil
        let frameID = try cursor.readUInt64()
        let sampleTime = Double(bitPattern: try cursor.readUInt64())
        let sampleRate = Double(bitPattern: try cursor.readUInt64())
        guard sampleTime.isFinite, sampleRate.isFinite, sampleRate >= 0 else {
            throw BinaryHotPathError.invalidField("non-finite audio timing")
        }
        let channelCount = Int(try cursor.readUInt16())
        let codecLen = Int(try cursor.readUInt8())
        let codecData = try cursor.readBytes(codecLen)
        guard let codec = String(data: codecData, encoding: .utf8) else {
            throw BinaryHotPathError.invalidField("invalid UTF-8 codec")
        }
        let audioLen = Int(try cursor.readUInt32())
        let audioData = try cursor.readBytes(audioLen)
        let message = AudioFrameMessage(
            frameID: frameID,
            sampleTime: sampleTime,
            audioData: audioData,
            sampleRate: sampleRate,
            channelCount: channelCount,
            codec: codec
        )
        return (message, sessionID)
    }

    // MARK: 0x05 Input

    public static func encodeInputEnvelope(_ envelope: DataChannelEnvelope) throws -> Data {
        guard envelope.kind == .inputCommand else {
            throw BinaryHotPathError.unexpectedMessageKind
        }
        let hasAuth = envelope.authCounter != nil && envelope.authNonce?.count == 12 && envelope.authTag?.count == 32
        var flags: UInt8 = 0
        if envelope.sessionID != nil { flags |= flagHasSessionID }
        if hasAuth { flags |= flagHasAuth }
        if envelope.authVersion == 2 { flags |= flagIsAuthV2 }

        let estimated = 2 + (envelope.sessionID != nil ? 16 : 0) + 8 + (hasAuth ? 52 : 0) + 4 + envelope.payload.count
        guard estimated <= maxFrameBytes else {
            throw BinaryHotPathError.oversizedPayload(actual: estimated, limit: maxFrameBytes)
        }

        var out = Data(capacity: estimated)
        out.append(wireVersion)
        out.append(flags)
        if let sessionID = envelope.sessionID { appendUUID(sessionID, to: &out) }
        appendBE(envelope.timestamp.timeIntervalSince1970.bitPattern, to: &out)
        if hasAuth,
           let counter = envelope.authCounter,
           let nonce = envelope.authNonce,
           let tag = envelope.authTag {
            appendBE(counter, to: &out)
            out.append(nonce)
            out.append(tag)
        }
        appendBE(UInt32(envelope.payload.count), to: &out)
        out.append(envelope.payload)
        return out
    }

    public static func decodeInputEnvelope(_ data: Data) throws -> DataChannelEnvelope {
        guard data.count <= maxFrameBytes else {
            throw BinaryHotPathError.oversizedPayload(actual: data.count, limit: maxFrameBytes)
        }
        var cursor = BinaryCursor(data: data)
        let version = try cursor.readUInt8()
        guard version == wireVersion else { throw BinaryHotPathError.unsupportedVersion(version) }
        let flags = try cursor.readUInt8()
        let sessionID = (flags & flagHasSessionID) != 0 ? try cursor.readUUID() : nil
        let tsSeconds = Double(bitPattern: try cursor.readUInt64())
        guard tsSeconds.isFinite else {
            throw BinaryHotPathError.invalidField("non-finite timestamp")
        }
        var authCounter: UInt64?
        var authNonce: Data?
        var authTag: Data?
        var authVersion: UInt8?
        if (flags & flagHasAuth) != 0 {
            authCounter = try cursor.readUInt64()
            authNonce = try cursor.readBytes(12)
            authTag = try cursor.readBytes(32)
            if (flags & flagIsAuthV2) != 0 {
                authVersion = 2
            }
        }
        let payloadLen = Int(try cursor.readUInt32())
        let payload = try cursor.readBytes(payloadLen)
        return DataChannelEnvelope(
            kind: .inputCommand,
            sessionID: sessionID,
            timestamp: Date(timeIntervalSince1970: tsSeconds),
            payload: payload,
            authCounter: authCounter,
            authNonce: authNonce,
            authTag: authTag,
            authVersion: authVersion
        )
    }

    // MARK: 0x06 File Chunk (Raw bytes, zero base64)

    public static func encodeFileChunk(
        _ chunk: FileTransferChunkMessage,
        sessionID: UUID?,
        timestamp: Date = Date(),
        sessionTokenHex: String? = nil,
        counter: UInt64? = nil,
        direction: ControlChannelAuthDirection = .clientToHost
    ) throws -> Data {
        let meta = FileChunkHeaderMetadata(
            transferID: chunk.transferID,
            sessionID: chunk.sessionID,
            senderDeviceID: chunk.senderDeviceID,
            fileName: chunk.fileName,
            sanitizedFileName: chunk.sanitizedFileName,
            fileSize: chunk.fileSize,
            checksum: chunk.checksum,
            createdAt: chunk.createdAt,
            chunkIndex: chunk.chunkIndex,
            totalChunks: chunk.totalChunks,
            byteOffset: chunk.byteOffset,
            chunkChecksum: chunk.chunkChecksum
        )
        let metaData = try JSONEncoder().encode(meta)
        var body = Data(capacity: 4 + metaData.count + 4 + chunk.data.count)
        appendBE(UInt32(metaData.count), to: &body)
        body.append(metaData)
        appendBE(UInt32(chunk.data.count), to: &body)
        body.append(chunk.data)

        var authNonce: Data?
        var authTag: Data?
        var authCounterValue: UInt64?
        var flags: UInt8 = 0
        if sessionID != nil { flags |= flagHasSessionID }

        if let sessionTokenHex,
           let counter,
           counter > 0,
           let token = DataChannelEnvelope.tokenFromHex(sessionTokenHex) {
            let nonce = DataChannelEnvelope.generateAuthNonce()
            guard let transcript = fileChunkAuthTranscript(
                direction: direction,
                sessionID: sessionID,
                timestamp: timestamp,
                counter: counter,
                nonce: nonce,
                body: body
            ) else {
                throw BinaryHotPathError.invalidField("file-chunk timestamp out of Int64 millisecond range")
            }
            let mac = HMAC<SHA256>.authenticationCode(for: transcript, using: SymmetricKey(data: token))
            authCounterValue = counter
            authNonce = nonce
            authTag = Data(mac)
            flags |= flagHasAuth | flagIsAuthV2
        }

        let estimated = 2 + (sessionID != nil ? 16 : 0) + 8 + (authTag != nil ? 52 : 0) + body.count
        guard estimated <= maxFrameBytes else {
            throw BinaryHotPathError.oversizedPayload(actual: estimated, limit: maxFrameBytes)
        }

        var out = Data(capacity: estimated)
        out.append(wireVersion)
        out.append(flags)
        if let sessionID { appendUUID(sessionID, to: &out) }
        appendBE(timestamp.timeIntervalSince1970.bitPattern, to: &out)
        if let authCounterValue, let authNonce, let authTag {
            appendBE(authCounterValue, to: &out)
            out.append(authNonce)
            out.append(authTag)
        }
        out.append(body)
        return out
    }

    public static func decodeFileChunk(_ data: Data) throws -> BinaryFileChunkFrame {
        guard data.count <= maxFrameBytes else {
            throw BinaryHotPathError.oversizedPayload(actual: data.count, limit: maxFrameBytes)
        }
        var cursor = BinaryCursor(data: data)
        let version = try cursor.readUInt8()
        guard version == wireVersion else { throw BinaryHotPathError.unsupportedVersion(version) }
        let flags = try cursor.readUInt8()
        let sessionID = (flags & flagHasSessionID) != 0 ? try cursor.readUUID() : nil
        let tsSeconds = Double(bitPattern: try cursor.readUInt64())
        guard tsSeconds.isFinite else {
            throw BinaryHotPathError.invalidField("non-finite file-chunk timestamp")
        }
        var authCounter: UInt64?
        var authNonce: Data?
        var authTag: Data?
        var authVersion: UInt8?
        if (flags & flagHasAuth) != 0 {
            authCounter = try cursor.readUInt64()
            authNonce = try cursor.readBytes(12)
            authTag = try cursor.readBytes(32)
            authVersion = (flags & flagIsAuthV2) != 0 ? 2 : 1
        }

        let bodyStart = cursor.offset
        let metaLen = Int(try cursor.readUInt32())
        let metaData = try cursor.readBytes(metaLen)
        let rawLen = Int(try cursor.readUInt32())
        let rawData = try cursor.readBytes(rawLen)
        let bodyEnd = cursor.offset
        let bodySlice = Data(data[(data.startIndex + bodyStart)..<(data.startIndex + bodyEnd)])

        let meta = try JSONDecoder().decode(FileChunkHeaderMetadata.self, from: metaData)
        let chunk = FileTransferChunkMessage(
            transferID: meta.transferID,
            sessionID: meta.sessionID,
            senderDeviceID: meta.senderDeviceID,
            fileName: meta.fileName,
            sanitizedFileName: meta.sanitizedFileName,
            fileSize: meta.fileSize,
            checksum: meta.checksum,
            createdAt: meta.createdAt,
            chunkIndex: meta.chunkIndex,
            totalChunks: meta.totalChunks,
            byteOffset: meta.byteOffset,
            chunkChecksum: meta.chunkChecksum,
            data: rawData
        )
        return BinaryFileChunkFrame(
            chunk: chunk,
            sessionID: sessionID,
            timestamp: Date(timeIntervalSince1970: tsSeconds),
            authCounter: authCounter,
            authNonce: authNonce,
            authTag: authTag,
            authVersion: authVersion,
            authenticatedBody: bodySlice
        )
    }

    public static func verifyFileChunkAuthentication(
        _ frame: BinaryFileChunkFrame,
        sessionTokenHex: String,
        expectedDirection: ControlChannelAuthDirection?
    ) -> Bool {
        guard let counter = frame.authCounter,
              let nonce = frame.authNonce,
              let tag = frame.authTag,
              let token = DataChannelEnvelope.tokenFromHex(sessionTokenHex),
              nonce.count == 12,
              tag.count == 32,
              counter > 0 else {
            return false
        }
        let key = SymmetricKey(data: token)
        let checkDirection: (ControlChannelAuthDirection) -> Bool = { direction in
            guard let transcript = fileChunkAuthTranscript(
                direction: direction,
                sessionID: frame.sessionID,
                timestamp: frame.timestamp,
                counter: counter,
                nonce: nonce,
                body: frame.authenticatedBody
            ) else {
                return false
            }
            let expected = HMAC<SHA256>.authenticationCode(for: transcript, using: key)
            return DataChannelEnvelope.constantTimeEqual(Data(expected), tag)
        }
        if let expectedDirection {
            return checkDirection(expectedDirection)
        }
        return checkDirection(.clientToHost) || checkDirection(.hostToClient)
    }

    private static func fileChunkAuthTranscript(
        direction: ControlChannelAuthDirection,
        sessionID: UUID?,
        timestamp: Date,
        counter: UInt64,
        nonce: Data,
        body: Data
    ) -> Data? {
        guard let tsMs = DataChannelEnvelope.safeTimestampMilliseconds(timestamp) else {
            return nil
        }
        var out = Data()
        out.append(fileChunkAuthDomain)
        out.append(direction.rawValue)
        appendBE(tsMs, to: &out)
        if let sessionID {
            appendBE(UInt32(16), to: &out)
            appendUUID(sessionID, to: &out)
        } else {
            appendBE(UInt32(0), to: &out)
        }
        appendBE(counter, to: &out)
        appendBE(UInt32(nonce.count), to: &out)
        out.append(nonce)
        appendBE(UInt32(body.count), to: &out)
        out.append(body)
        return out
    }

    // MARK: Binary Primitives

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendUUID(_ uuid: UUID, to data: inout Data) {
        var raw = uuid.uuid
        withUnsafeBytes(of: &raw) { data.append(contentsOf: $0) }
    }

    private struct BinaryCursor {
        let data: Data
        var offset: Int = 0

        mutating func readUInt8() throws -> UInt8 {
            guard offset + 1 <= data.count else { throw BinaryHotPathError.truncated }
            let value = data[data.startIndex + offset]
            offset += 1
            return value
        }

        mutating func readUInt16() throws -> UInt16 {
            try readBE(UInt16.self)
        }

        mutating func readUInt32() throws -> UInt32 {
            try readBE(UInt32.self)
        }

        mutating func readUInt64() throws -> UInt64 {
            try readBE(UInt64.self)
        }

        mutating func readUUID() throws -> UUID {
            let bytes = try readBytes(16)
            var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            _ = withUnsafeMutableBytes(of: &raw) { bytes.copyBytes(to: $0) }
            return UUID(uuid: raw)
        }

        mutating func readBytes(_ count: Int) throws -> Data {
            guard count >= 0, offset + count <= data.count else {
                throw BinaryHotPathError.truncated
            }
            let start = data.startIndex + offset
            offset += count
            return Data(data[start..<(start + count)])
        }

        private mutating func readBE<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { throw BinaryHotPathError.truncated }
            let start = data.startIndex + offset
            offset += size
            var value: T = 0
            _ = withUnsafeMutableBytes(of: &value) { dest in
                data[start..<(start + size)].copyBytes(to: dest)
            }
            return T(bigEndian: value)
        }
    }
}

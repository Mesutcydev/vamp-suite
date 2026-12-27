import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import SharedProtocol
import TransportWebRTC

/// Manages bidirectional clipboard sync between this Mac and the paired Mac host.
/// All operations are explicit/user-triggered — no background polling or auto-sync.
@MainActor
final class ClientClipboardSyncManager: ObservableObject {

    @Published private(set) var isSyncing = false
    @Published private(set) var lastSyncedText: String?

    /// The host answers a clipboard request; it never has a reason to push on its own. A reply is
    /// accepted only inside this window after the user asked, so a peer cannot overwrite the
    /// clipboard (and Universal Clipboard with it) at will.
    private static let replyWindow: TimeInterval = 10
    private static let maxClipboardBytes = 256 * 1024
    private var awaitingReplyUntil: Date?
    private var syncResetTask: Task<Void, Never>?

    deinit {
        syncResetTask?.cancel()
    }

    // Set by the view when a session is active.
    var sessionID: UUID?
    var sendEnvelope: ((DataChannelEnvelope) throws -> Void)?

    private var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "client.clipboard.enabled") as? Bool ?? true
    }

    // MARK: - Incoming (host → client)

    /// Called by ClientSessionCoordinator when a clipboardSync arrives from the host.
    func receive(_ message: ClipboardSyncMessage) {
        guard isEnabled,
              message.sessionID == sessionID,
              message.source == "host",
              !message.text.isEmpty,
              message.text.utf8.count <= Self.maxClipboardBytes,
              let deadline = awaitingReplyUntil, Date() < deadline else { return }
        awaitingReplyUntil = nil
        syncResetTask?.cancel()
        syncResetTask = nil
        ClipboardBridge.setString(message.text)
        lastSyncedText = message.text
        isSyncing = false
    }

    // MARK: - Outgoing (client → host)

    /// Push the client Mac's current clipboard text to the host.
    @discardableResult
    func pushToHost() -> Bool {
        guard isEnabled,
              let sessionID, let sendEnvelope,
              let text = ClipboardBridge.string, !text.isEmpty else { return false }
        return pushTextToHost(text, sessionID: sessionID, sendEnvelope: sendEnvelope)
    }

    /// Push explicit text to the host. Terminal OSC 52 writes use this path
    /// so a remote command can opt into the same user-triggered clipboard
    /// bridge without first mutating the phone clipboard twice.
    @discardableResult
    func pushTextToHost(_ text: String) -> Bool {
        guard isEnabled,
              let sessionID, let sendEnvelope else { return false }
        return pushTextToHost(text, sessionID: sessionID, sendEnvelope: sendEnvelope)
    }

    private func pushTextToHost(
        _ text: String,
        sessionID: UUID,
        sendEnvelope: (DataChannelEnvelope) throws -> Void
    ) -> Bool {
        guard !text.isEmpty, text.utf8.count <= Self.maxClipboardBytes else { return false }
        let message = ClipboardSyncMessage(sessionID: sessionID, text: text, source: "client")
        guard let envelope = try? DataChannelEnvelope.clipboardSync(message) else { return false }
        do {
            try sendEnvelope(envelope)
            return true
        } catch {
            return false
        }
    }

    /// Ask the host to push its current clipboard to us.
    @discardableResult
    func requestFromHost() -> Bool {
        guard isEnabled, let sessionID, let sendEnvelope else { return false }
        syncResetTask?.cancel()
        syncResetTask = nil
        isSyncing = true
        awaitingReplyUntil = Date().addingTimeInterval(Self.replyWindow)
        let message = ClipboardRequestMessage(sessionID: sessionID)
        guard let envelope = try? DataChannelEnvelope.clipboardRequest(message) else {
            isSyncing = false
            awaitingReplyUntil = nil
            return false
        }
        do {
            try sendEnvelope(envelope)
        } catch {
            isSyncing = false
            awaitingReplyUntil = nil
            return false
        }
        // Reset syncing flag after a short window — host reply cancels this task via receive(_:).
        syncResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            self.isSyncing = false
            self.syncResetTask = nil
        }
        return true
    }

    // MARK: - Session lifecycle

    func activate(sessionID: UUID, send: @escaping (DataChannelEnvelope) throws -> Void) {
        // Mac App Store & App Stream Store editions are View Only: never sync the local clipboard to the host.
        // Vamp Control iOS (VAMP_CONTROL_APP) is gated at runtime by effectiveSessionMode != .viewOnly.
        #if VAMP_APP_STORE && !VAMP_CONTROL_APP
        return
        #endif
        syncResetTask?.cancel()
        syncResetTask = nil
        self.sessionID = sessionID
        self.sendEnvelope = send
        lastSyncedText = nil
    }

    func deactivate() {
        syncResetTask?.cancel()
        syncResetTask = nil
        awaitingReplyUntil = nil
        sessionID = nil
        sendEnvelope = nil
        isSyncing = false
        lastSyncedText = nil
    }
}

private enum ClipboardBridge {
    static var string: String? {
        #if canImport(UIKit)
        UIPasteboard.general.string
        #elseif canImport(AppKit)
        NSPasteboard.general.string(forType: .string)
        #else
        nil
        #endif
    }

    static func setString(_ newValue: String?) {
        #if canImport(UIKit)
        UIPasteboard.general.string = newValue
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        if let newValue {
            NSPasteboard.general.setString(newValue, forType: .string)
        }
        #endif
    }
}

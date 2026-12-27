import Foundation

/// Sent by either side to push clipboard plaintext to the other device.
/// Only plaintext is supported — no binary, no rich text, no images.
/// Security: transferred only over the active authenticated session data channel.
/// Content is bounded to maxContentLength to guard against oversized payloads.
public struct ClipboardSyncMessage: Codable, Hashable, Sendable {
    public let sessionID: UUID
    public let text: String     // plaintext only
    public let source: String   // "host" or "client"

    public static let maxContentLength = 65_536

    public init(sessionID: UUID, text: String, source: String) {
        self.sessionID = sessionID
        self.text = String(text.prefix(Self.maxContentLength))
        self.source = source
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionID: try container.decode(UUID.self, forKey: .sessionID),
            text: try container.decode(String.self, forKey: .text),
            source: try container.decode(String.self, forKey: .source)
        )
    }
}

/// Sent by the client to ask the host to push its current clipboard content.
/// The host responds with a `ClipboardSyncMessage`.
public struct ClipboardRequestMessage: Codable, Hashable, Sendable {
    public let sessionID: UUID

    public init(sessionID: UUID) {
        self.sessionID = sessionID
    }
}

/// Additive acknowledgement sent in response to a `ClipboardSyncMessage` so the sender
/// can confirm delivery or surface policy rejection (e.g. view-only or disabled clipboard)
/// without breaking v1 peers that do not emit or expect acknowledgements.
public struct ClipboardAckMessage: Codable, Hashable, Sendable {
    public var sessionID: UUID
    public var changeID: UUID?
    public var source: String
    public var accepted: Bool
    public var byteCount: Int?
    public var reason: String?
    public var acknowledgedAt: Date

    public init(
        sessionID: UUID,
        changeID: UUID? = nil,
        source: String,
        accepted: Bool,
        byteCount: Int? = nil,
        reason: String? = nil,
        acknowledgedAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.changeID = changeID
        self.source = source
        self.accepted = accepted
        self.byteCount = byteCount
        self.reason = reason
        self.acknowledgedAt = acknowledgedAt
    }
}

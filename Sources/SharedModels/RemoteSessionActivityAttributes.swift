#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation

@available(iOS 16.1, *)
public struct RemoteSessionActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var hostDisplayName: String
        public var qualitySummary: String
        public var startedAt: Date
        public var isReconnecting: Bool
        /// One-line agent / task-plan summary from `AgentControlRoomModel`.
        public var agentSummary: String?
        /// Number of pending agent approvals needing attention.
        public var pendingApprovalCount: Int

        public init(
            hostDisplayName: String,
            qualitySummary: String,
            startedAt: Date,
            isReconnecting: Bool,
            agentSummary: String? = nil,
            pendingApprovalCount: Int = 0
        ) {
            self.hostDisplayName = hostDisplayName
            self.qualitySummary = qualitySummary
            self.startedAt = startedAt
            self.isReconnecting = isReconnecting
            self.agentSummary = agentSummary
            self.pendingApprovalCount = pendingApprovalCount
        }
    }

    public var sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}
#endif

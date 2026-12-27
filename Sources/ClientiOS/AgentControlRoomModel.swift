import Combine
import Foundation
import SharedModels
import SharedProtocol

/// Aggregates live persistent terminal and coding-agent sessions (Claude, Codex,
/// OpenCode, Gemini, etc.), semantic turn status, `SessionTaskPlan` progress, and
/// pending approvals across connected Macs.
///
/// Designed to be platform-independent (no UIKit/AppKit or `TerminalWorkspaceViewModel`
/// dependency) so iOS Control Room views, macOS Control Room views, and Live Activities
/// can observe the same authoritative model.
@MainActor
final class AgentControlRoomModel: ObservableObject {
    static let shared = AgentControlRoomModel()

    enum AgentTurnStatus: String, Codable, Hashable, Sendable {
        case idle
        case opening
        case thinking
        case streaming
        case awaitingApproval
        case completed
        case failed
        case suspended
        case closed

        var isRunning: Bool {
            switch self {
            case .opening, .thinking, .streaming, .awaitingApproval:
                return true
            case .idle, .completed, .failed, .suspended, .closed:
                return false
            }
        }

        var label: String {
            switch self {
            case .idle: return "Idle"
            case .opening: return "Starting"
            case .thinking: return "Thinking"
            case .streaming: return "Working"
            case .awaitingApproval: return "Needs approval"
            case .completed: return "Done"
            case .failed: return "Failed"
            case .suspended: return "Reconnecting"
            case .closed: return "Closed"
            }
        }
    }

    struct PendingApprovalItem: Identifiable, Equatable, Hashable, Sendable {
        let id: UUID
        let hostID: String
        let hostName: String
        let sessionID: UUID
        let terminalID: UUID
        let provider: AgentProviderKind?
        let command: String
        let requestedAt: Date

        init(
            id: UUID = UUID(),
            hostID: String,
            hostName: String,
            sessionID: UUID,
            terminalID: UUID,
            provider: AgentProviderKind?,
            command: String,
            requestedAt: Date = Date()
        ) {
            self.id = id
            self.hostID = hostID
            self.hostName = hostName
            self.sessionID = sessionID
            self.terminalID = terminalID
            self.provider = provider
            self.command = command
            self.requestedAt = requestedAt
        }
    }

    struct AgentSessionEntry: Identifiable, Equatable, Hashable, Sendable {
        let id: UUID // terminalID
        let sessionID: UUID
        let hostID: String
        var hostName: String
        var title: String
        var provider: AgentProviderKind?
        var workingDirectory: String?
        var providerSessionIdentifier: String?
        var turnStatus: AgentTurnStatus
        var latestMessagePreview: String?
        var latestThinkingPreview: String?
        var failureReason: String?
        var taskPlan: SessionTaskPlan?
        var pendingApproval: PendingApprovalItem?
        var lastUpdatedAt: Date

        var isAgentSession: Bool {
            provider != nil || taskPlan != nil
        }

        var isRunning: Bool {
            turnStatus.isRunning
        }

        var needsAttention: Bool {
            pendingApproval != nil || turnStatus == .awaitingApproval || turnStatus == .failed
        }

        var providerDisplayName: String {
            guard let provider else { return "Shell" }
            switch provider {
            case .claude: return "Claude"
            case .codex: return "Codex"
            case .openCode: return "OpenCode"
            case .gemini: return "Gemini"
            case .grok: return "Grok"
            case .pi: return "Pi"
            case .commandCode: return "CommandCode"
            case .kimi: return "Kimi"
            case .qwen: return "Qwen"
            case .aider: return "Aider"
            }
        }

        var taskProgressSummary: String? {
            guard let plan = taskPlan, !plan.tasks.isEmpty else { return nil }
            return "\(plan.completedCount)/\(plan.tasks.count)"
        }
    }

    @Published private(set) var sessions: [AgentSessionEntry] = []
    @Published private(set) var pendingApprovals: [PendingApprovalItem] = []
    @Published private(set) var activeHostCount: Int = 0

    /// Optional callback invoked when a Control Room view approves or denies a pending item.
    var onResolveApproval: ((PendingApprovalItem, Bool) -> Void)?

    private var entriesByTerminalID: [UUID: AgentSessionEntry] = [:]
    private var taskCoordinators: [UUID: SessionTaskCoordinator] = [:]

    init() {}

    // MARK: - Aggregated Metrics

    var runningAgentCount: Int {
        sessions.filter(\.isRunning).count
    }

    var hasPendingApprovals: Bool {
        !pendingApprovals.isEmpty
    }

    var completedTaskCount: Int {
        sessions.compactMap(\.taskPlan).reduce(0) { $0 + $1.completedCount }
    }

    var totalTaskCount: Int {
        sessions.compactMap(\.taskPlan).reduce(0) { $0 + $1.tasks.count }
    }

    /// Compact one-line summary suitable for Live Activities and compact status pills.
    var liveActivitySummary: String {
        if let approval = pendingApprovals.first {
            let label = approval.provider.map { Self.providerLabel($0) } ?? approval.hostName
            if pendingApprovals.count == 1 {
                return "\(label) waiting for approval"
            }
            return "\(pendingApprovals.count) agent approvals pending"
        }
        let running = sessions.filter(\.isRunning)
        if running.count == 1, let active = running.first {
            if let progress = active.taskProgressSummary {
                return "\(active.providerDisplayName) · \(progress) tasks"
            }
            return "\(active.providerDisplayName) · \(active.turnStatus.label)"
        }
        if running.count > 1 {
            if totalTaskCount > 0 {
                return "\(running.count) agents active · \(completedTaskCount)/\(totalTaskCount)"
            }
            return "\(running.count) agents active"
        }
        if !sessions.isEmpty {
            return "\(sessions.count) session\(sessions.count == 1 ? "" : "s") ready"
        }
        return "No active agents"
    }

    func sessions(forHostID hostID: String) -> [AgentSessionEntry] {
        sessions.filter { $0.hostID == hostID }
    }

    func sessions(forProvider provider: AgentProviderKind) -> [AgentSessionEntry] {
        sessions.filter { $0.provider == provider }
    }

    // MARK: - Mutations & Event Ingestion

    func upsertSession(
        terminalID: UUID,
        sessionID: UUID,
        hostID: String,
        hostName: String,
        title: String,
        provider: AgentProviderKind? = nil,
        workingDirectory: String? = nil,
        turnStatus: AgentTurnStatus = .idle,
        taskPlan: SessionTaskPlan? = nil
    ) {
        let now = Date()
        if var existing = entriesByTerminalID[terminalID] {
            existing.hostName = hostName
            if !title.isEmpty { existing.title = title }
            if let provider { existing.provider = provider }
            if let workingDirectory { existing.workingDirectory = workingDirectory }
            existing.turnStatus = turnStatus
            if let taskPlan {
                existing.taskPlan = taskPlan
                taskCoordinators[terminalID] = SessionTaskCoordinator(plan: taskPlan)
            }
            existing.lastUpdatedAt = now
            entriesByTerminalID[terminalID] = existing
        } else {
            let entry = AgentSessionEntry(
                id: terminalID,
                sessionID: sessionID,
                hostID: hostID,
                hostName: hostName,
                title: title.isEmpty ? (provider.map(Self.providerLabel) ?? "Terminal") : title,
                provider: provider,
                workingDirectory: workingDirectory,
                providerSessionIdentifier: nil,
                turnStatus: turnStatus,
                latestMessagePreview: nil,
                latestThinkingPreview: nil,
                failureReason: nil,
                taskPlan: taskPlan,
                pendingApproval: nil,
                lastUpdatedAt: now
            )
            entriesByTerminalID[terminalID] = entry
            if let taskPlan {
                taskCoordinators[terminalID] = SessionTaskCoordinator(plan: taskPlan)
            }
        }
        rebuildPublishedState()
    }

    func applyTerminalReady(
        _ message: TerminalReadyMessage,
        hostID: String,
        hostName: String,
        title: String? = nil,
        provider: AgentProviderKind? = nil,
        workingDirectory: String? = nil
    ) {
        let resolvedTitle = title ?? entriesByTerminalID[message.terminalID]?.title
            ?? provider.map(Self.providerLabel) ?? "Terminal"
        let currentStatus = entriesByTerminalID[message.terminalID]?.turnStatus
        let nextStatus: AgentTurnStatus = (currentStatus == .opening || currentStatus == .suspended || currentStatus == nil)
            ? .idle
            : (currentStatus ?? .idle)
        upsertSession(
            terminalID: message.terminalID,
            sessionID: message.sessionID,
            hostID: hostID,
            hostName: hostName,
            title: resolvedTitle,
            provider: provider ?? entriesByTerminalID[message.terminalID]?.provider,
            workingDirectory: workingDirectory ?? entriesByTerminalID[message.terminalID]?.workingDirectory,
            turnStatus: nextStatus
        )
    }

    func applyTerminalClose(_ message: TerminalCloseMessage) {
        guard var entry = entriesByTerminalID[message.terminalID] else { return }
        entry.turnStatus = .closed
        entry.pendingApproval = nil
        entry.failureReason = message.reason
        entry.lastUpdatedAt = Date()
        entriesByTerminalID[message.terminalID] = entry
        rebuildPublishedState()
    }

    func applyTaskPlanEvent(
        _ message: SessionTaskEventMessage,
        hostID: String,
        hostName: String
    ) {
        guard message.event.isBound(toSessionID: message.sessionID, terminalID: message.terminalID) else {
            return
        }
        var coordinator = taskCoordinators[message.terminalID] ?? SessionTaskCoordinator(
            plan: entriesByTerminalID[message.terminalID]?.taskPlan
        )
        let updatedPlan = coordinator.apply(message.event)
        taskCoordinators[message.terminalID] = coordinator

        var entry = ensureEntry(
            terminalID: message.terminalID,
            sessionID: message.sessionID,
            hostID: hostID,
            hostName: hostName,
            provider: nil
        )
        entry.taskPlan = updatedPlan
        if let plan = updatedPlan {
            switch plan.state {
            case .planning, .running:
                if entry.turnStatus == .idle || entry.turnStatus == .completed {
                    entry.turnStatus = .streaming
                }
            case .paused:
                if entry.turnStatus == .streaming || entry.turnStatus == .thinking {
                    entry.turnStatus = .idle
                }
            case .failed:
                entry.turnStatus = .failed
            case .completed, .cancelled:
                break
            }
        }
        entry.lastUpdatedAt = Date()
        entriesByTerminalID[message.terminalID] = entry
        rebuildPublishedState()
    }

    func applyProviderSemanticEvent(
        _ message: ProviderSemanticEventMessage,
        hostID: String,
        hostName: String
    ) {
        var entry = ensureEntry(
            terminalID: message.terminalID,
            sessionID: message.sessionID,
            hostID: hostID,
            hostName: hostName,
            provider: message.provider
        )
        entry.provider = message.provider
        if entry.title == "Terminal" {
            entry.title = Self.providerLabel(message.provider)
        }

        switch message.event {
        case .messageDelta(let delta):
            entry.turnStatus = .streaming
            entry.failureReason = nil
            let combined = (entry.latestMessagePreview ?? "") + delta
            entry.latestMessagePreview = String(combined.suffix(400))
        case .thinkingDelta(let delta):
            entry.turnStatus = .thinking
            let combined = (entry.latestThinkingPreview ?? "") + delta
            entry.latestThinkingPreview = String(combined.suffix(240))
        case .taskPlan(let taskEvent):
            var coordinator = taskCoordinators[message.terminalID] ?? SessionTaskCoordinator(plan: entry.taskPlan)
            entry.taskPlan = coordinator.apply(taskEvent)
            taskCoordinators[message.terminalID] = coordinator
        case .permissionRequested(let command):
            let approval = PendingApprovalItem(
                hostID: hostID,
                hostName: hostName,
                sessionID: message.sessionID,
                terminalID: message.terminalID,
                provider: message.provider,
                command: command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? command!
                    : "Agent action"
            )
            entry.pendingApproval = approval
            entry.turnStatus = .awaitingApproval
        case .sessionIdentifier(let identifier):
            entry.providerSessionIdentifier = identifier
        case .completed:
            entry.turnStatus = .completed
            entry.pendingApproval = nil
            entry.latestThinkingPreview = nil
        case .failed(let reason):
            entry.turnStatus = .failed
            entry.pendingApproval = nil
            entry.failureReason = reason
        }

        entry.lastUpdatedAt = Date()
        entriesByTerminalID[message.terminalID] = entry
        rebuildPublishedState()
    }

    func applySessionSnapshot(
        _ snapshot: SessionSnapshotMessage,
        hostID: String,
        hostName: String
    ) {
        let now = Date()
        for terminal in snapshot.terminals {
            if terminal.state == "reaped" {
                if var existing = entriesByTerminalID[terminal.terminalID] {
                    existing.turnStatus = .closed
                    existing.pendingApproval = nil
                    existing.lastUpdatedAt = now
                    entriesByTerminalID[terminal.terminalID] = existing
                }
                continue
            }

            let status: AgentTurnStatus = terminal.state == "detached" ? .suspended : .idle
            if var existing = entriesByTerminalID[terminal.terminalID] {
                existing.hostName = hostName
                if existing.turnStatus == .closed || existing.turnStatus == .suspended {
                    existing.turnStatus = status
                }
                if let cwd = terminal.workspacePath, !cwd.isEmpty {
                    existing.workingDirectory = cwd
                }
                existing.lastUpdatedAt = now
                entriesByTerminalID[terminal.terminalID] = existing
            } else {
                entriesByTerminalID[terminal.terminalID] = AgentSessionEntry(
                    id: terminal.terminalID,
                    sessionID: snapshot.sessionID,
                    hostID: hostID,
                    hostName: hostName,
                    title: terminal.workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Terminal",
                    provider: nil,
                    workingDirectory: terminal.workspacePath,
                    providerSessionIdentifier: nil,
                    turnStatus: status,
                    latestMessagePreview: nil,
                    latestThinkingPreview: nil,
                    failureReason: nil,
                    taskPlan: nil,
                    pendingApproval: nil,
                    lastUpdatedAt: now
                )
            }
        }
        rebuildPublishedState()
    }

    func resolveApproval(id: UUID, approved: Bool) {
        guard let approval = pendingApprovals.first(where: { $0.id == id }) else { return }
        if var entry = entriesByTerminalID[approval.terminalID], entry.pendingApproval?.id == id {
            entry.pendingApproval = nil
            entry.turnStatus = approved ? .streaming : .idle
            entry.lastUpdatedAt = Date()
            entriesByTerminalID[approval.terminalID] = entry
            rebuildPublishedState()
        }
        onResolveApproval?(approval, approved)
    }

    /// Marks all non-closed sessions for a host as suspended (e.g. transient transport disconnect).
    func markHostSuspended(hostID: String) {
        var changed = false
        let now = Date()
        for (id, var entry) in entriesByTerminalID where entry.hostID == hostID && entry.turnStatus != .closed {
            entry.turnStatus = .suspended
            entry.lastUpdatedAt = now
            entriesByTerminalID[id] = entry
            changed = true
        }
        if changed { rebuildPublishedState() }
    }

    func removeSession(terminalID: UUID) {
        entriesByTerminalID.removeValue(forKey: terminalID)
        taskCoordinators.removeValue(forKey: terminalID)
        rebuildPublishedState()
    }

    func removeHost(hostID: String) {
        let removedIDs = entriesByTerminalID.values.filter { $0.hostID == hostID }.map(\.id)
        for id in removedIDs {
            entriesByTerminalID.removeValue(forKey: id)
            taskCoordinators.removeValue(forKey: id)
        }
        if !removedIDs.isEmpty { rebuildPublishedState() }
    }

    func clearAll() {
        entriesByTerminalID.removeAll()
        taskCoordinators.removeAll()
        rebuildPublishedState()
    }

    // MARK: - Helpers

    private func ensureEntry(
        terminalID: UUID,
        sessionID: UUID,
        hostID: String,
        hostName: String,
        provider: AgentProviderKind?
    ) -> AgentSessionEntry {
        if let existing = entriesByTerminalID[terminalID] {
            return existing
        }
        return AgentSessionEntry(
            id: terminalID,
            sessionID: sessionID,
            hostID: hostID,
            hostName: hostName,
            title: provider.map(Self.providerLabel) ?? "Terminal",
            provider: provider,
            workingDirectory: nil,
            providerSessionIdentifier: nil,
            turnStatus: .idle,
            latestMessagePreview: nil,
            latestThinkingPreview: nil,
            failureReason: nil,
            taskPlan: nil,
            pendingApproval: nil,
            lastUpdatedAt: Date()
        )
    }

    private func rebuildPublishedState() {
        let sorted = entriesByTerminalID.values.sorted { lhs, rhs in
            if lhs.needsAttention != rhs.needsAttention {
                return lhs.needsAttention && !rhs.needsAttention
            }
            if lhs.isRunning != rhs.isRunning {
                return lhs.isRunning && !rhs.isRunning
            }
            return lhs.lastUpdatedAt > rhs.lastUpdatedAt
        }
        sessions = sorted
        pendingApprovals = sorted.compactMap(\.pendingApproval)
        activeHostCount = Set(sorted.filter { $0.turnStatus != .closed }.map(\.hostID)).count
    }

    private static func providerLabel(_ provider: AgentProviderKind) -> String {
        switch provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .openCode: return "OpenCode"
        case .gemini: return "Gemini"
        case .grok: return "Grok"
        case .pi: return "Pi"
        case .commandCode: return "CommandCode"
        case .kimi: return "Kimi"
        case .qwen: return "Qwen"
        case .aider: return "Aider"
        }
    }
}

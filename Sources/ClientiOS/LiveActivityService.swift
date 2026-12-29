import Foundation
import SharedModels

/// User preference for Live Activity and Dynamic Island session cards.
/// Defaults to `false` (off) until the user opts in from Settings.
enum LiveActivityPreferences {
    static let enabledKey = "client.liveActivity.enabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static var isEnabled: Bool {
        isEnabled(defaults: .standard)
    }
}

#if canImport(AppIntents) && os(iOS)
import AppIntents
#endif

#if canImport(ActivityKit) && os(iOS)
import ActivityKit

@available(iOS 16.1, *)
@MainActor
final class LiveActivityService {
    private var activeSessionID: UUID?
    private var activity: Activity<RemoteSessionActivityAttributes>?
    /// Chains async ActivityKit `update`/`end` calls in strict FIFO order so rapid
    /// network-quality updates never race with each other or with session teardown.
    private var pendingOperationTask: Task<Void, Never>?

    func start(
        sessionID: UUID,
        hostDisplayName: String,
        quality: NetworkQuality,
        startedAt: Date,
        agentSummary: String? = nil,
        pendingApprovalCount: Int = 0
    ) {
        guard LiveActivityPreferences.isEnabled else {
            end()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        cleanupStaleActivities(keeping: sessionID)

        if let existing = existingActivity(for: sessionID) {
            activity = existing
            activeSessionID = sessionID
            update(
                hostDisplayName: hostDisplayName,
                quality: quality,
                startedAt: startedAt,
                isReconnecting: false,
                agentSummary: agentSummary,
                pendingApprovalCount: pendingApprovalCount
            )
            return
        }

        let attributes = RemoteSessionActivityAttributes(sessionID: sessionID.uuidString)
        let state = RemoteSessionActivityAttributes.ContentState(
            hostDisplayName: hostDisplayName,
            qualitySummary: quality.summaryText,
            startedAt: startedAt,
            isReconnecting: false,
            agentSummary: agentSummary,
            pendingApprovalCount: pendingApprovalCount
        )
        let requested: Activity<RemoteSessionActivityAttributes>?
        if #available(iOS 16.2, *) {
            let content = ActivityContent(state: state, staleDate: nil)
            requested = try? Activity.request(attributes: attributes, content: content, pushType: nil)
        } else {
            requested = try? Activity.request(attributes: attributes, contentState: state, pushType: nil)
        }
        activity = requested
        activeSessionID = requested != nil ? sessionID : nil
    }

    func update(
        hostDisplayName: String,
        quality: NetworkQuality,
        startedAt: Date,
        isReconnecting: Bool,
        agentSummary: String? = nil,
        pendingApprovalCount: Int = 0
    ) {
        guard LiveActivityPreferences.isEnabled else {
            end()
            return
        }
        guard let activity else { return }
        let state = RemoteSessionActivityAttributes.ContentState(
            hostDisplayName: hostDisplayName,
            qualitySummary: quality.summaryText,
            startedAt: startedAt,
            isReconnecting: isReconnecting,
            agentSummary: agentSummary,
            pendingApprovalCount: pendingApprovalCount
        )
        enqueueOperation {
            if #available(iOS 16.2, *) {
                await activity.update(ActivityContent(state: state, staleDate: nil))
            } else {
                await activity.update(using: state)
            }
        }
    }

    func end() {
        let currentSessionID = activeSessionID?.uuidString
        let trackedActivity = activity
        self.activity = nil
        self.activeSessionID = nil

        enqueueOperation {
            if let trackedActivity {
                await Self.endActivity(trackedActivity)
            }

            if let currentSessionID {
                for existing in Activity<RemoteSessionActivityAttributes>.activities where existing.attributes.sessionID == currentSessionID {
                    await Self.endActivity(existing)
                }
            } else {
                // No tracked session ID: dismiss all remaining activities so orphaned
                // Live Activities / Dynamic Island cards are cleared immediately.
                for existing in Activity<RemoteSessionActivityAttributes>.activities {
                    await Self.endActivity(existing)
                }
            }
        }
    }

    private func enqueueOperation(_ work: @escaping @Sendable () async -> Void) {
        let previous = pendingOperationTask
        pendingOperationTask = Task {
            await previous?.value
            await work()
        }
    }

    private func existingActivity(for sessionID: UUID) -> Activity<RemoteSessionActivityAttributes>? {
        return Activity<RemoteSessionActivityAttributes>.activities.first {
            $0.attributes.sessionID == sessionID.uuidString
        }
    }

    private func cleanupStaleActivities(keeping sessionID: UUID) {
        let keepID = sessionID.uuidString
        let activities = Activity<RemoteSessionActivityAttributes>.activities
        let matchingActivities = activities.filter { $0.attributes.sessionID == keepID }

        Task {
            for activity in activities where activity.attributes.sessionID != keepID {
                await Self.endActivity(activity)
            }

            for duplicate in matchingActivities.dropFirst() {
                await Self.endActivity(duplicate)
            }
        }
    }

    /// Centralised availability split so the deprecated `end(dismissalPolicy:)`
    /// is only reached on iOS 16.1, while 16.2+ uses the new
    /// `end(_:dismissalPolicy:)` API.  Keeping both paths in one helper avoids
    /// the repeated `#available` blocks at every callsite.
    private static func endActivity(_ activity: Activity<RemoteSessionActivityAttributes>) async {
        if #available(iOS 16.2, *) {
            await activity.end(nil, dismissalPolicy: .immediate)
        } else {
            await activity.end(dismissalPolicy: .immediate)
        }
    }
}
#else
@MainActor
final class LiveActivityService {
    func start(sessionID: UUID, hostDisplayName: String, quality: NetworkQuality, startedAt: Date) {}
    func update(hostDisplayName: String, quality: NetworkQuality, startedAt: Date, isReconnecting: Bool) {}
    func end() {}
}
#endif

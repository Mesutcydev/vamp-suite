import Foundation
import SharedModels

#if os(macOS)
import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import ScreenCaptureKit

private final class ProcessPromptGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var promptedKinds: Set<PermissionKind> = []

    func claim(_ kind: PermissionKind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if promptedKinds.contains(kind) { return false }
        promptedKinds.insert(kind)
        return true
    }
}

public final class MacHostPermissionService: PermissionServiceProtocol {
    private let policy: MacHostRuntimePolicy
    /// Hard cap: each permission kind may present at most one OS sheet per process.
    private static let promptGuard = ProcessPromptGuard()

    public init(policy: MacHostRuntimePolicy = .current) {
        self.policy = policy
    }

    public func currentStates() async -> [PermissionState] {
        guard policy.supportsScreenCapture else { return [] }
        var states = [await screenRecordingState()]
        if policy.requiresAccessibilityPermission {
            states.append(refreshStateSync(for: .accessibility))
        }
        return states
    }

    public func refreshState(for kind: PermissionKind) async -> PermissionState {
        switch kind {
        case .screenRecording:
            guard policy.supportsScreenCapture else {
                return PermissionState(kind: kind, authorizationState: .restricted, lastCheckedAt: Date())
            }
            return await screenRecordingState()
        case .accessibility, .localNetwork, .microphone:
            return refreshStateSync(for: kind)
        }
    }

    public func requestPermission(for kind: PermissionKind) async throws -> PermissionState {
        switch kind {
        case .screenRecording:
            guard policy.supportsScreenCapture else {
                return PermissionState(kind: kind, authorizationState: .restricted, lastCheckedAt: Date())
            }
            if CGPreflightScreenCaptureAccess() {
                return await screenRecordingState()
            }
            guard Self.claimOSPrompt(for: .screenRecording) else {
                return await screenRecordingState()
            }
            await MainActor.run {
                if #available(macOS 14.0, *) {
                    NSApplication.shared.activate()
                } else {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                _ = CGRequestScreenCaptureAccess()
            }
        case .accessibility:
            guard policy.canRequestAccessibilityPermission else {
                return refreshStateSync(for: kind)
            }
            if AXIsProcessTrusted() {
                return refreshStateSync(for: kind)
            }
            guard Self.claimOSPrompt(for: .accessibility) else {
                return refreshStateSync(for: kind)
            }
            await MainActor.run {
                let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                let options = [promptKey: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
        case .localNetwork, .microphone:
            break
        }
        return await refreshState(for: kind)
    }

    private static func claimOSPrompt(for kind: PermissionKind) -> Bool {
        promptGuard.claim(kind)
    }

    public func friendlyStatuses() async -> [FriendlyPermissionStatus] {
        guard policy.supportsScreenCapture else { return [] }
        let screenRecording = await screenRecordingState()

        var statuses = [FriendlyPermissionStatus(
            kind: .screenRecording,
            title: title(for: .screenRecording),
            summary: summary(for: .screenRecording, state: screenRecording.authorizationState, isRequired: true),
            helperText: helperText(for: .screenRecording),
            authorizationState: screenRecording.authorizationState,
            isRequired: true,
            settingsButtonTitle: settingsButtonTitle(for: .screenRecording)
        )]

        if policy.canRequestAccessibilityPermission {
            let accessibility = refreshStateSync(for: .accessibility)
            statuses.append(FriendlyPermissionStatus(
                kind: .accessibility,
                title: title(for: .accessibility),
                summary: summary(for: .accessibility, state: accessibility.authorizationState, isRequired: policy.requiresAccessibilityPermission),
                helperText: helperText(for: .accessibility),
                authorizationState: accessibility.authorizationState,
                isRequired: policy.requiresAccessibilityPermission,
                settingsButtonTitle: settingsButtonTitle(for: .accessibility)
            ))
        }

        return statuses
    }

    public func openSettings(for kind: PermissionKind) async throws {
        guard policy.supportsScreenCapture || kind != .screenRecording else { return }
        if kind == .accessibility && !policy.canRequestAccessibilityPermission {
            return
        }
        guard let url = settingsURL(for: kind) else {
            return
        }
        _ = await MainActor.run {
            NSWorkspace.shared.open(url)
        }
    }

    private func refreshStateSync(for kind: PermissionKind) -> PermissionState {
        let authorizationState: PermissionAuthorizationState
        switch kind {
        case .screenRecording:
            authorizationState = CGPreflightScreenCaptureAccess() ? .granted : .denied
        case .accessibility:
            authorizationState = policy.canRequestAccessibilityPermission
                ? (AXIsProcessTrusted() ? .granted : .denied)
                : .restricted
        case .localNetwork, .microphone:
            authorizationState = .unknown
        }
        return PermissionState(kind: kind, authorizationState: authorizationState, lastCheckedAt: Date())
    }

    private func screenRecordingState() async -> PermissionState {
        // Never call ScreenCaptureKit while CoreGraphics says access is denied:
        // SCShareableContent can present the native permission sheet during a
        // polling refresh, which caused repeated prompts during host setup.
        // Keep the synchronous preflight off Swift's cooperative pool because
        // the macOS privacy daemon can stall it on some OS releases.
        let preflightGranted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: CGPreflightScreenCaptureAccess())
            }
        }

        if !preflightGranted {
            return PermissionState(
                kind: .screenRecording,
                authorizationState: .denied,
                lastCheckedAt: Date()
            )
        }

        // Once preflight is granted, SCK is only a settling/availability check;
        // trust the grant if the probe is still catching up after System Settings.
        let resolved: PermissionAuthorizationState = await withTaskGroup(of: PermissionAuthorizationState?.self) { group in
            group.addTask {
                let signal: ScreenRecordingPermissionResolver.ShareableContentSignal
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    signal = content.displays.isEmpty ? .deniedEmptyDisplays : .granted
                } catch {
                    signal = .error
                }
                return ScreenRecordingPermissionResolver.resolve(
                    preflight: .granted,
                    shareableContent: signal,
                    timedOut: false
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return nil }
                return ScreenRecordingPermissionResolver.resolve(
                    preflight: .granted,
                    shareableContent: nil,
                    timedOut: true
                )
            }
            for await candidate in group {
                if let candidate {
                    group.cancelAll()
                    return candidate
                }
            }
            return .granted
        }

        return PermissionState(
            kind: .screenRecording,
            authorizationState: resolved,
            lastCheckedAt: Date()
        )
    }

    private func settingsURL(for kind: PermissionKind) -> URL? {
        // macOS 13+ uses the PrivacySecurity extension URL scheme.
        // The old com.apple.preference.security scheme stopped working on macOS 13+.
        switch kind {
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
        case .localNetwork:
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork")
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone")
        }
    }

    private func title(for kind: PermissionKind) -> String {
        switch kind {
        case .screenRecording:
            return "Screen Recording"
        case .accessibility:
            return "Accessibility"
        case .localNetwork:
            return "Local Network"
        case .microphone:
            return "Microphone"
        }
    }

    private func helperText(for kind: PermissionKind) -> String {
        switch kind {
        case .screenRecording:
            return "Needed so ScreenCaptureKit can capture your Mac display for the remote stream. If an older MacHost build is already approved, enable this updated build in System Settings and relaunch it."
        case .accessibility:
            if policy.canRequestAccessibilityPermission {
                if policy.supportsRemoteInput {
                    return "Needed so trusted clients can control the pointer, keyboard, and shortcuts. If only an older MacHost build is listed as approved, re-enable this updated build in System Settings."
                }
                return "Needed so trusted clients can type your Mac login password from the lock screen when Remote Unlock is enabled. If only an older MacHost build is listed as approved, re-enable this updated build in System Settings."
            }
            return "This sandboxed build runs in View Only mode because it cannot inject keyboard or pointer events."
        case .localNetwork:
            return "Needed for LAN discovery and local signaling."
        case .microphone:
            return "Reserved for future audio support."
        }
    }

    private func summary(for kind: PermissionKind, state: PermissionAuthorizationState, isRequired: Bool) -> String {
        if kind == .accessibility && !isRequired {
            return "Not available in this build"
        }
        switch state {
        case .unknown:
            return "Needs checking"
        case .notDetermined:
            return "Not requested"
        case .denied:
            return "Needs approval"
        case .granted:
            return "Ready"
        case .restricted:
            return "Restricted"
        }
    }

    private func settingsButtonTitle(for kind: PermissionKind) -> String {
        switch kind {
        case .screenRecording:
            return "Open Screen Recording"
        case .accessibility:
            if !policy.canRequestAccessibilityPermission {
                return "Sandboxed View Only"
            }
            return "Open Accessibility"
        case .localNetwork:
            return "Open Local Network"
        case .microphone:
            return "Open Microphone"
        }
    }
}
#endif

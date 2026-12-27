import Foundation
import LocalAuthentication
import SwiftUI

@MainActor
final class AppLockService: ObservableObject {

    @AppStorage("client.security.appLockEnabled") var isEnabled = false {
        didSet {
            if !isEnabled {
                isLocked = false
                authError = nil
                backgroundedUptime = nil
            }
        }
    }

    @Published private(set) var isLocked = false
    @Published private(set) var isAuthenticating = false
    @Published private(set) var authError: String?
    @Published private(set) var biometryType: LABiometryType = .none

    /// Monotonic `ProcessInfo.processInfo.systemUptime` captured when the scene first
    /// entered background so wall-clock jumps (NTP/manual time changes) cannot bypass or
    /// falsely trigger App Lock.
    private var backgroundedUptime: TimeInterval?
    private let gracePeriod: TimeInterval = 15

    init() {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        biometryType = ctx.biometryType
        if isEnabled { isLocked = true }
    }

    func handleSceneBackground() {
        guard isEnabled, !isLocked else { return }
        // Dedupe repeated background notifications (e.g. both UIScene notification and
        // SwiftUI scenePhase) so a second callback never resets the grace clock.
        guard backgroundedUptime == nil else { return }
        backgroundedUptime = ProcessInfo.processInfo.systemUptime
    }

    func handleSceneActive() {
        guard isEnabled, !isLocked else { return }
        // If the app never entered .background (e.g. Control Center, incoming call, or the
        // Face ID sheet dismissing right after unlock), do not re-lock.
        guard let backgroundedUptime else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - backgroundedUptime
        self.backgroundedUptime = nil
        if elapsed < 0 || elapsed > gracePeriod { lock() }
    }

    func authenticate() async {
        guard isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        authError = nil
        defer { isAuthenticating = false }

        let ctx = LAContext()
        ctx.localizedCancelTitle = "Cancel"

        // `.deviceOwnerAuthentication` uses Face ID / Touch ID first and offers native
        // passcode fallback if biometrics fail or lock out.
        let policy: LAPolicy = .deviceOwnerAuthentication

        do {
            let ok = try await ctx.evaluatePolicy(policy, localizedReason: "Unlock Vamp Control")
            if ok {
                backgroundedUptime = nil
                isLocked = false
            }
        } catch let laErr as LAError {
            switch laErr.code {
            case .userCancel, .appCancel, .systemCancel:
                break
            case .biometryLockout:
                authError = "Too many attempts. Use passcode."
            case .biometryNotAvailable, .biometryNotEnrolled:
                authError = "Biometrics unavailable. Use passcode."
            default:
                authError = laErr.localizedDescription
            }
        } catch {
            authError = error.localizedDescription
        }
    }

    private func lock() {
        isLocked = true
        authError = nil
    }
}

import Foundation
import LocalAuthentication
import Security

/// Biometric-gated Keychain store for per-Mac login passwords used by Remote Unlock
/// (both Vamp Sync's locked-Mac overlay and macOS Screen Sharing's Lock Screen).
///
/// Passwords live strictly on this device (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`,
/// never synced to iCloud) and are only read after `LAContext` authenticates the device
/// owner with Face ID, Touch ID, Optic ID, or the device passcode.
enum MacUnlockCredentialStore {
    private static let service = "com.mesutcy.remotedesktop.macunlock.password"

    enum BiometryKind: Equatable {
        case faceID
        case touchID
        case opticID
        case passcode

        var displayName: String {
            switch self {
            case .faceID: return "Face ID"
            case .touchID: return "Touch ID"
            case .opticID: return "Optic ID"
            case .passcode: return "Passcode"
            }
        }

        var symbolName: String {
            switch self {
            case .faceID: return "faceid"
            case .touchID: return "touchid"
            case .opticID: return "opticid"
            case .passcode: return "lock.open"
            }
        }

        var isBiometric: Bool {
            self != .passcode
        }
    }

    enum AuthError: LocalizedError {
        case cancelled
        case biometryLockout
        case unavailable
        case noSavedPassword
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .cancelled:
                return nil
            case .biometryLockout:
                return "Too many biometric attempts. Use your device passcode."
            case .unavailable:
                return "Device authentication isn’t set up on this device."
            case .noSavedPassword:
                return "No saved Mac password for this host yet."
            case .failed(let message):
                return message
            }
        }
    }

    static var currentBiometry: BiometryKind {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return .passcode
        }
        switch context.biometryType {
        case .faceID:
            return .faceID
        case .touchID:
            return .touchID
        default:
            if #available(iOS 17.0, macOS 15.0, *) {
                if context.biometryType == .opticID {
                    return .opticID
                }
            }
            return .passcode
        }
    }

    static var canAuthenticateDeviceOwner: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Checks whether a password entry exists in Keychain without loading its secret bytes.
    static func hasSavedPassword(for hostKey: String) -> Bool {
        let normalized = normalizedKey(hostKey)
        guard !normalized.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    @discardableResult
    static func savePassword(_ password: String, for hostKey: String) -> Bool {
        let normalized = normalizedKey(hostKey)
        guard !normalized.isEmpty, !password.isEmpty, let data = password.data(using: .utf8) else {
            return false
        }
        deletePassword(for: normalized)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func deletePassword(for hostKey: String) {
        let normalized = normalizedKey(hostKey)
        guard !normalized.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Prompts Face ID / Touch ID (with native passcode fallback) and returns the stored password.
    @MainActor
    static func authenticateAndLoadPassword(for hostKey: String, macName: String) async throws -> String {
        let normalized = normalizedKey(hostKey)
        guard hasSavedPassword(for: normalized) else {
            throw AuthError.noSavedPassword
        }
        try await authenticateDeviceOwner(reason: "Unlock \(macName)")
        guard let password = loadPasswordUnchecked(for: normalized), !password.isEmpty else {
            throw AuthError.noSavedPassword
        }
        return password
    }

    /// Prompts Face ID / Touch ID (with native passcode fallback) without reading Keychain.
    /// Useful when authenticating before submitting credentials already held in memory for a
    /// Screen Sharing session.
    @MainActor
    static func authenticateDeviceOwner(reason: String) async throws {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            throw AuthError.unavailable
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if !ok {
                throw AuthError.cancelled
            }
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel:
                throw AuthError.cancelled
            case .biometryLockout:
                throw AuthError.biometryLockout
            case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
                throw AuthError.unavailable
            default:
                throw AuthError.failed(laError.localizedDescription)
            }
        } catch let authError as AuthError {
            throw authError
        } catch {
            throw AuthError.failed(error.localizedDescription)
        }
    }

    private static func loadPasswordUnchecked(for normalizedKey: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalizedKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation
import LocalAuthentication
import Security

/// Biometric-gated Keychain store for per-Mac login passwords used by Remote Unlock
/// (both Vamp Sync's locked-Mac overlay and macOS Screen Sharing's Lock Screen).
///
/// Passwords live strictly on this device (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`,
/// never synced to iCloud) and are only read after `LAContext` authenticates the device
/// owner with Face ID, Touch ID, Optic ID, or the device passcode. The Keychain enforces the
/// same check itself (`.userPresence`), so the password stays sealed even if the app is not
/// the one asking.
enum MacUnlockCredentialStore {
    /// Items the Keychain itself guards. Written under their own name so an older item is only
    /// removed once its guarded copy exists.
    private static let guardedService = "com.mesutcy.remotedesktop.macunlock.password.guarded"
    /// Items from before the Keychain check. Still written by the website Mac app, whose
    /// signature carries no Keychain entitlement (`errSecMissingEntitlement`).
    private static let service = "com.mesutcy.remotedesktop.macunlock.password"

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        #if os(macOS)
        // Access control exists only in the data protection Keychain.
        if service == guardedService { query[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return query
    }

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
        return [guardedService, service].contains { name in
            let silent = LAContext()
            silent.interactionNotAllowed = true
            var query = baseQuery(service: name, account: normalized)
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = silent
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            // "Interaction not allowed" means it is there and would have to ask.
            return status == errSecSuccess || status == errSecInteractionNotAllowed
        }
    }

    @discardableResult
    static func savePassword(_ password: String, for hostKey: String) -> Bool {
        let normalized = normalizedKey(hostKey)
        guard !normalized.isEmpty, !password.isEmpty, let data = password.data(using: .utf8) else {
            return false
        }
        let status = saveGuarded(data, account: normalized)
        #if os(macOS)
        guard status == errSecMissingEntitlement else { return status == errSecSuccess }
        let query = baseQuery(service: service, account: normalized)
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else { return false }
        var plain = query
        plain[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        plain[kSecValueData as String] = data
        return SecItemAdd(plain as CFDictionary, nil) == errSecSuccess
        #else
        return status == errSecSuccess
        #endif
    }

    /// Stores the password behind the Keychain's own user check using atomic
    /// `SecItemUpdate`-then-`SecItemAdd` so an existing password is never deleted
    /// before the replacement succeeds. Drops the legacy unguarded item only after success.
    private static func saveGuarded(_ data: Data, account: String) -> OSStatus {
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil
        ) else { return errSecParam }
        let query = baseQuery(service: guardedService, account: account)
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        let status: OSStatus
        if updateStatus == errSecItemNotFound {
            var guarded = query
            guarded[kSecAttrAccessControl as String] = access
            guarded[kSecValueData as String] = data
            status = SecItemAdd(guarded as CFDictionary, nil)
        } else {
            status = updateStatus
        }
        if status == errSecSuccess {
            SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        }
        return status
    }

    static func deletePassword(for hostKey: String) {
        let normalized = normalizedKey(hostKey)
        guard !normalized.isEmpty else { return }
        for name in [guardedService, service] {
            SecItemDelete(baseQuery(service: name, account: normalized) as CFDictionary)
        }
    }

    /// Prompts Face ID / Touch ID (with native passcode fallback) and returns the stored password.
    @MainActor
    static func authenticateAndLoadPassword(for hostKey: String, macName: String) async throws -> String {
        let normalized = normalizedKey(hostKey)
        guard hasSavedPassword(for: normalized) else {
            throw AuthError.noSavedPassword
        }
        let context = try await authenticateDeviceOwner(reason: "Unlock \(macName)")
        // Off the main thread: the Keychain may have to ask again, and that call blocks.
        let (status, password) = await Task.detached { loadPassword(for: normalized, context: context) }.value
        if status == errSecUserCanceled { throw AuthError.cancelled }
        if status == errSecItemNotFound { throw AuthError.noSavedPassword }
        if status != errSecSuccess {
            let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error (\(status))"
            throw AuthError.failed(detail)
        }
        guard let password, !password.isEmpty else {
            throw AuthError.noSavedPassword
        }
        return password
    }

    /// Prompts Face ID / Touch ID (with native passcode fallback) without reading Keychain.
    /// Useful when authenticating before submitting credentials already held in memory for a
    /// Screen Sharing session.
    @MainActor
    @discardableResult
    static func authenticateDeviceOwner(reason: String) async throws -> LAContext {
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
            return context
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

    /// `context` has just authenticated the owner, so a guarded item opens without a second prompt.
    private static func loadPassword(for normalizedKey: String, context: LAContext) -> (OSStatus, String?) {
        func read(_ name: String) -> (OSStatus, String?) {
            var query = baseQuery(service: name, account: normalizedKey)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = context
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            return (status, (item as? Data).flatMap { String(data: $0, encoding: .utf8) })
        }
        let guarded = read(guardedService)
        guard guarded.0 == errSecItemNotFound || guarded.0 == errSecMissingEntitlement else { return guarded }
        let older = read(service)
        // Move it under the Keychain's own check. On failure the older item simply stays.
        if let password = older.1, !password.isEmpty { _ = saveGuarded(Data(password.utf8), account: normalizedKey) }
        return older
    }

    private static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

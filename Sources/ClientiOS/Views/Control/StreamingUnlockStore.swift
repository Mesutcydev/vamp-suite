import CryptoKit
import Foundation
import SharedModels
import StoreKit

/// Vamp Pro: a one-time, non-consumable unlock that removes the daily streaming cap.
/// Each store app has its own App Store Connect IAP, matched here by platform.
@MainActor
final class StreamingUnlockStore: ObservableObject {
    static var productID: String {
        #if os(macOS)
        "com.vamp.desktop.unlimited"
        #else
        "com.vamp.remote.unlimited"
        #endif
    }

    /// Only the shipped App Store edition sells Pro. TestFlight betas and website/sideload
    /// builds stay unlimited, as their Open Source copy says.
    static var isEnforced: Bool { VampProductIdentity.enforcesProUnlock }

    /// The password unlock exists for internal testing of the paywall on TestFlight
    /// betas only. App Store release builds (channel `app-store`) never offer it and
    /// never accept the password, and website/sideload builds have nothing to unlock.
    static var allowsSecretUnlock: Bool { VampProductIdentity.distributionChannel == "testflight" }

    /// SHA-256 of the TestFlight unlock password. The plaintext never ships in any binary.
    private static let secretUnlockPasswordHash: Data = Data([
        0xfc, 0xb2, 0x13, 0xb1, 0x99, 0x14, 0xa3, 0x1c, 0xde, 0x42, 0xa9, 0x84, 0x40, 0xd4, 0x07, 0x69,
        0x61, 0x33, 0x9e, 0xa4, 0x55, 0x47, 0x07, 0x68, 0xb3, 0x90, 0x15, 0x8e, 0xc7, 0x18, 0x87, 0x15,
    ])
    private static let secretUnlockDefaultsKey = "client.pro.betaUnlock"

    @Published private(set) var product: Product?
    @Published private(set) var isPurchased = false
    @Published private(set) var isLoading = false
    @Published private(set) var debugUnlockEnabled = false
    @Published private(set) var betaUnlockEnabled = false
    @Published var purchaseError: String?
    @Published var purchaseNotice: String?

    private var updatesTask: Task<Void, Never>?

    /// Debug builds can simulate Pro without a purchase. Release builds never set
    /// `debugUnlockEnabled`, and only TestFlight builds can set `betaUnlockEnabled`.
    var isEffectivelyUnlocked: Bool { isPurchased || debugUnlockEnabled || betaUnlockEnabled }

    init() {
        if Self.allowsSecretUnlock {
            betaUnlockEnabled = UserDefaults.standard.bool(forKey: Self.secretUnlockDefaultsKey)
        }
        guard Self.isEnforced else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                await self?.handle(update)
            }
        }
        Task { await refreshEntitlements() }
    }

    deinit {
        updatesTask?.cancel()
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            product = try await Product.products(for: [Self.productID]).first
        } catch {
            purchaseError = "Couldn’t load the Pro price. Check your connection and try again."
        }
        await refreshEntitlements()
    }

    func purchase() async {
        guard let product else {
            purchaseError = "Pro isn’t available right now. Try again in a moment."
            return
        }
        isLoading = true
        defer { isLoading = false }
        purchaseError = nil
        purchaseNotice = nil
        do {
            switch try await product.purchase() {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    purchaseError = "The purchase couldn’t be verified."
                    return
                }
                await transaction.finish()
                await refreshEntitlements()
            case .userCancelled:
                break
            case .pending:
                purchaseNotice = "Purchase is waiting for approval."
            @unknown default:
                break
            }
        } catch {
            purchaseError = "The purchase didn’t complete. Try again."
        }
    }

    func restore() async {
        isLoading = true
        defer { isLoading = false }
        purchaseError = nil
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            purchaseNotice = isPurchased ? nil : "No Pro purchase was found for this Apple ID."
        } catch {
            purchaseError = "Couldn’t restore purchases. Try again."
        }
    }

    func enableDebugUnlock() {
        #if DEBUG
        debugUnlockEnabled = true
        #endif
    }

    func disableDebugUnlock() {
        #if DEBUG
        debugUnlockEnabled = false
        #endif
    }

    /// TestFlight-only password unlock. No-ops (returns false) on every other channel,
    /// including the App Store release build, regardless of the password given.
    @discardableResult
    func attemptSecretUnlock(password: String) -> Bool {
        guard Self.allowsSecretUnlock else { return false }
        let digest = SHA256.hash(data: Data(password.utf8))
        guard Data(digest) == Self.secretUnlockPasswordHash else { return false }
        betaUnlockEnabled = true
        UserDefaults.standard.set(true, forKey: Self.secretUnlockDefaultsKey)
        return true
    }

    func disableSecretUnlock() {
        guard Self.allowsSecretUnlock else { return }
        betaUnlockEnabled = false
        UserDefaults.standard.set(false, forKey: Self.secretUnlockDefaultsKey)
    }

    private func refreshEntitlements() async {
        var owned = false
        for await entitlement in Transaction.currentEntitlements {
            if case .verified(let transaction) = entitlement,
               transaction.productID == Self.productID,
               transaction.revocationDate == nil {
                owned = true
            }
        }
        isPurchased = owned
    }

    private func handle(_ result: VerificationResult<Transaction>) async {
        if case .verified(let transaction) = result {
            await transaction.finish()
        }
        await refreshEntitlements()
    }
}

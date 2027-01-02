#if VAMP_TESTFLIGHT
import CryptoKit
#endif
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

    /// The password unlock exists ONLY in TestFlight builds (`VAMP_TESTFLIGHT` +
    /// `VampDistributionChannel == "testflight"`). App Store and Release builds compile
    /// all secret-unlock logic and UI out completely.
    static var allowsSecretUnlock: Bool {
        #if VAMP_TESTFLIGHT
        VampProductIdentity.distributionChannel == "testflight"
        #else
        false
        #endif
    }

    #if VAMP_TESTFLIGHT
    /// SHA-256 of the TestFlight unlock password. Compiled into TestFlight builds only.
    private static let secretUnlockPasswordHash: Data = Data([
        0xfc, 0xb2, 0x13, 0xb1, 0x99, 0x14, 0xa3, 0x1c, 0xde, 0x42, 0xa9, 0x84, 0x40, 0xd4, 0x07, 0x69,
        0x61, 0x33, 0x9e, 0xa4, 0x55, 0x47, 0x07, 0x68, 0xb3, 0x90, 0x15, 0x8e, 0xc7, 0x18, 0x87, 0x15,
    ])
    private static let secretUnlockDefaultsKey = "client.pro.betaUnlock"
    #endif

    @Published private(set) var product: Product?
    @Published private(set) var isPurchased = false
    @Published private(set) var isLoading = false
    #if DEBUG
    @Published private(set) var debugUnlockEnabled = false
    #endif
    #if VAMP_TESTFLIGHT
    @Published private(set) var betaUnlockEnabled = false
    #endif
    @Published var purchaseError: String?
    @Published var purchaseNotice: String?

    private var updatesTask: Task<Void, Never>?

    /// Debug builds can simulate Pro without a purchase, and TestFlight builds can
    /// toggle `betaUnlockEnabled` via the secret password unlock. Release / App Store
    /// builds evaluate only `isPurchased`.
    var isEffectivelyUnlocked: Bool {
        #if DEBUG
        if debugUnlockEnabled { return true }
        #endif
        #if VAMP_TESTFLIGHT
        if betaUnlockEnabled { return true }
        #endif
        return isPurchased
    }

    init() {
        #if VAMP_TESTFLIGHT
        if Self.allowsSecretUnlock {
            betaUnlockEnabled = UserDefaults.standard.bool(forKey: Self.secretUnlockDefaultsKey)
        }
        #endif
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
        purchaseError = nil
        purchaseNotice = nil
        do {
            product = try await Product.products(for: [Self.productID]).first
        } catch {
            purchaseError = String(localized: "Couldn’t load the Pro price. Check your connection and try again.")
        }
        await refreshEntitlements()
    }

    func clearMessages() {
        purchaseError = nil
        purchaseNotice = nil
    }

    func purchase() async {
        guard let product else {
            purchaseError = String(localized: "Pro isn’t available right now. Try again in a moment.")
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
                    purchaseError = String(localized: "The purchase couldn’t be verified.")
                    return
                }
                await transaction.finish()
                await refreshEntitlements()
            case .userCancelled:
                break
            case .pending:
                purchaseNotice = String(localized: "Purchase is waiting for approval.")
            @unknown default:
                break
            }
        } catch {
            purchaseError = String(localized: "The purchase didn’t complete. Try again.")
        }
    }

    func restore() async {
        isLoading = true
        defer { isLoading = false }
        purchaseError = nil
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            purchaseNotice = isPurchased ? nil : String(localized: "No Pro purchase was found for this Apple ID.")
        } catch {
            purchaseError = String(localized: "Couldn’t restore purchases. Try again.")
        }
    }

    #if DEBUG
    func enableDebugUnlock() {
        debugUnlockEnabled = true
    }

    func disableDebugUnlock() {
        debugUnlockEnabled = false
    }
    #endif

    #if VAMP_TESTFLIGHT
    /// TestFlight-only password unlock. Compiled out of App Store and Release builds,
    /// and additionally checks the runtime distribution channel.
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
    #endif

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

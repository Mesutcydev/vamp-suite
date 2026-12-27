import Foundation

/// Product names for each distribution channel. App identities and transport
/// compatibility stay stable across channels.
/// Delegates to `VampDistributionPolicy` as the single source of truth.
public enum VampProductIdentity {
    /// The Info.plist distribution channel. The build specs set `website`
    /// (sideloaded IPAs and notarized website builds), `app-store` (the shipped
    /// App Store edition), and `testflight` (store-signed beta uploads).
    public static var distributionChannel: String? {
        VampDistributionPolicy.current.distributionChannel
    }

    /// True for builds headed to the App Store listing, TestFlight betas included:
    /// they carry store branding and the store-only feature gates.
    public static var isStoreDistribution: Bool {
        VampDistributionPolicy.current.isStoreDistribution
    }

    /// Only the shipped App Store edition sells Vamp Pro. TestFlight betas and
    /// website/sideload builds stream without the daily cap.
    public static var enforcesProUnlock: Bool {
        VampDistributionPolicy.current.enforcesProUnlock
    }

    public static var syncName: String { VampDistributionPolicy.current.syncName }
    public static var streamName: String { VampDistributionPolicy.current.streamName }
}

/// Stable product pages work before and after a store listing is published.
/// Store IDs and release artifact URLs belong on those pages, not in clients.
public enum VampProductLinks {
    public static let syncDownload = URL(string: "https://thevamp.app/sync/#download")!
    public static let syncEditions = URL(string: "https://thevamp.app/sync/#editions")!
    public static let stream = URL(string: "https://thevamp.app/stream/")!
    public static let privacy = URL(string: "https://thevamp.app/privacy/")!
    public static let support = URL(string: "https://github.com/Mesutcydev/vamp-suite/issues")!
}

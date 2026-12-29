import Foundation
import Security
import SharedUtilities

/// A saved macOS Screen Sharing / VNC Mac entry.
/// Passwords are never stored here; they live exclusively in the iOS Keychain via `ScreenSharingCredentialStore`.
public struct SavedScreenSharingHost: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var displayName: String
    public var hostname: String
    public var port: UInt16
    public var username: String
    public var authMode: RFBAuthMode
    public var remembersPassword: Bool
    public var bonjourServiceName: String?
    public var lastConnected: Date?
    public var updatedAt: Date?
    public var viewOnly: Bool
    public var sshTunnel: SSHTunnelConfiguration?

    public init(
        id: UUID = UUID(),
        displayName: String,
        hostname: String,
        port: UInt16 = 5900,
        username: String = "",
        authMode: RFBAuthMode = .macAccount,
        remembersPassword: Bool = true,
        bonjourServiceName: String? = nil,
        lastConnected: Date? = nil,
        viewOnly: Bool = false,
        sshTunnel: SSHTunnelConfiguration? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.hostname = hostname
        self.port = port
        self.username = username
        self.authMode = authMode
        self.remembersPassword = remembersPassword
        self.bonjourServiceName = bonjourServiceName
        self.lastConnected = lastConnected
        self.updatedAt = updatedAt
        self.viewOnly = viewOnly
        self.sshTunnel = sshTunnel
    }

    public var usesSSHTunnel: Bool {
        sshTunnel?.enabled == true
    }

    public var isTailscale: Bool {
        StorePrivateNetworkConnectionPolicy.isTailscaleHost(hostname)
            || hostname.lowercased().hasSuffix(".ts.net")
    }

    public var isLoopbackTunnel: Bool {
        let lower = hostname.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1"
    }

    /// Parses a user-entered Screen Sharing address such as `192.168.1.20`,
    /// `my-mac.local:5900`, `vnc://100.64.0.5`, or `[fd7a:...]:5901`.
    public static func parseAddress(_ raw: String) -> (hostname: String, port: UInt16)? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for prefix in ["vnc://", "rfb://", "screensharing://"] {
            if trimmed.lowercased().hasPrefix(prefix) {
                trimmed = String(trimmed.dropFirst(prefix.count))
                break
            }
        }
        // Drop any trailing slash or path
        if let slashIdx = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slashIdx])
        }
        // Strip optional user@ prefix
        if let atIdx = trimmed.lastIndex(of: "@") {
            trimmed = String(trimmed[trimmed.index(after: atIdx)...])
        }
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }

        // Bracketed IPv6: [addr]:port or [addr]
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            guard !host.isEmpty else { return nil }
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.isEmpty {
                return (host, 5900)
            }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
            return (host, port)
        }

        // Single colon: host:port (unbracketed IPv6 has multiple colons)
        let colons = trimmed.filter { $0 == ":" }.count
        if colons == 1, let colonIdx = trimmed.firstIndex(of: ":") {
            let host = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portStr = String(trimmed[trimmed.index(after: colonIdx)...])
            guard !host.isEmpty, let port = UInt16(portStr), port > 0 else { return nil }
            return (host, port)
        }

        return (trimmed, 5900)
    }
}

/// Keychain-backed password storage for saved Screen Sharing Macs.
public enum ScreenSharingCredentialStore {
    private static let service = "com.mesutcy.remotedesktop.screensharing.password"

    public static func savePassword(_ password: String, for hostID: UUID) {
        let account = hostID.uuidString
        guard !password.isEmpty, let data = password.data(using: .utf8) else {
            deletePassword(for: hostID)
            return
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public static func loadPassword(for hostID: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func deletePassword(for hostID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Manages saved Screen Sharing Macs and nearby Bonjour `_rfb._tcp` Macs in one observable library,
/// with optional iCloud KVS metadata sync across iPhone, iPad, and Mac (passwords always stay in Keychain).
@MainActor
public final class ScreenSharingLibraryViewModel: ObservableObject {
    @Published public private(set) var savedHosts: [SavedScreenSharingHost] = []
    @Published public private(set) var nearbyHosts: [DiscoveredRFBHost] = []
    @Published public var iCloudSyncEnabled: Bool {
        didSet {
            defaults.set(iCloudSyncEnabled, forKey: iCloudSyncPrefKey)
            if iCloudSyncEnabled {
                pushToCloud()
                pullFromCloud()
            }
        }
    }

    private let defaults: UserDefaults
    private let cloudStore: NSUbiquitousKeyValueStore?
    private let defaultsKey = "com.remotedesktop.screenSharingHosts.v1"
    private let tombstonesKey = "com.remotedesktop.screenSharingHosts.deleted.v1"
    private let iCloudSyncPrefKey = "com.remotedesktop.screenSharingHosts.iCloudSync"
    private static let maxTombstones = 200
    private let browser = RFBBonjourBrowser()
    private nonisolated(unsafe) var cloudObserver: NSObjectProtocol?
    private var deletedTombstones: [UUID: Date] = [:]
    private var hasStarted = false

    public static var defaultCloudStore: NSUbiquitousKeyValueStore? {
        #if DIRECTDIST
        return nil
        #else
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        if bundleID == "com.mesutcy.remotedesktop.stream" || bundleID.isEmpty {
            return nil
        }
        #if os(macOS)
        guard hasUbiquitousKVStoreEntitlement else {
            return nil
        }
        #endif
        return NSUbiquitousKeyValueStore.default
        #endif
    }

    #if os(macOS)
    private static var hasUbiquitousKVStoreEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.ubiquity-kvstore-identifier" as CFString,
            nil
        )
        if let id = value as? String {
            return !id.isEmpty
        }
        return false
    }
    #endif

    public init(
        defaults: UserDefaults = .standard,
        cloudStore: NSUbiquitousKeyValueStore? = ScreenSharingLibraryViewModel.defaultCloudStore
    ) {
        self.defaults = defaults
        self.cloudStore = cloudStore
        let storedPref = defaults.object(forKey: iCloudSyncPrefKey) as? Bool
        self.iCloudSyncEnabled = storedPref ?? (cloudStore != nil)
        loadTombstones()
        loadSavedHosts()
        if iCloudSyncEnabled {
            pullFromCloud()
        }
        observeCloudChanges()
    }

    deinit {
        if let cloudObserver {
            NotificationCenter.default.removeObserver(cloudObserver)
        }
    }

    public var supportsICloudSync: Bool {
        cloudStore != nil
    }

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true
        refresh()
    }

    public func refresh() {
        browser.start { [weak self] discovered in
            Task { @MainActor [weak self] in
                self?.nearbyHosts = discovered
            }
        }
    }

    public func stop() {
        hasStarted = false
        browser.stop()
    }

    /// Nearby Bonjour Screen Sharing Macs that are not already in `savedHosts`.
    public var unsavedNearbyHosts: [DiscoveredRFBHost] {
        nearbyHosts.filter { nearby in
            !savedHosts.contains { saved in
                matches(saved: saved, nearby: nearby)
            }
        }
    }

    /// Returns whether a saved host is currently advertising on the local network via `_rfb._tcp`.
    public func isReachableLocally(_ saved: SavedScreenSharingHost) -> Bool {
        nearbyHosts.contains { matches(saved: saved, nearby: $0) }
    }

    /// Resolves the best address to connect to for a saved host (preferring fresh LAN IP if seen nearby).
    /// Respects custom non-default ports so manually configured ports (e.g. `:5901`) are never overwritten.
    public func resolvedConnectTarget(for saved: SavedScreenSharingHost) -> (hostname: String, port: UInt16) {
        if let nearby = nearbyHosts.first(where: { matches(saved: saved, nearby: $0) }),
           saved.port == 5900 || saved.port == nearby.port {
            return (nearby.connectHost, nearby.port)
        }
        return (saved.hostname, saved.port)
    }

    private func endpointKey(for host: SavedScreenSharingHost) -> String {
        let targetHost = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let tunnel = host.sshTunnel, tunnel.enabled {
            let jumpHost = tunnel.sshHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let jumpUser = tunnel.sshUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return "ssh://\(jumpUser)@\(jumpHost):\(tunnel.sshPort)->\(targetHost):\(host.port)"
        }
        return "direct://\(targetHost):\(host.port)"
    }

    @discardableResult
    public func saveHost(_ host: SavedScreenSharingHost, password: String?) -> SavedScreenSharingHost {
        var updated = host
        updated.updatedAt = host.updatedAt ?? Date()
        if updated.authMode != .macAccount {
            updated.username = ""
        }
        if updated.authMode == .none {
            updated.remembersPassword = false
        }
        let targetKey = endpointKey(for: updated)
        if let index = savedHosts.firstIndex(where: { $0.id == host.id }) {
            savedHosts[index] = updated
        } else if let existingIdx = savedHosts.firstIndex(where: { endpointKey(for: $0) == targetKey }) {
            updated.id = savedHosts[existingIdx].id
            savedHosts[existingIdx] = updated
        } else {
            savedHosts.insert(updated, at: 0)
        }

        if updated.authMode == .none || !updated.remembersPassword {
            ScreenSharingCredentialStore.deletePassword(for: updated.id)
        } else if let password, !password.isEmpty {
            ScreenSharingCredentialStore.savePassword(password, for: updated.id)
        }

        deletedTombstones.removeValue(forKey: updated.id)
        persistTombstones()
        persistSavedHosts()
        return updated
    }

    public func markConnected(_ hostID: UUID) {
        guard let index = savedHosts.firstIndex(where: { $0.id == hostID }) else { return }
        let now = Date()
        savedHosts[index].lastConnected = now
        savedHosts[index].updatedAt = now
        let item = savedHosts.remove(at: index)
        savedHosts.insert(item, at: 0)
        persistSavedHosts()
    }

    public func forgetHost(_ hostID: UUID) {
        if let existing = savedHosts.first(where: { $0.id == hostID }),
           let tunnel = existing.sshTunnel, !tunnel.sshHost.isEmpty {
            let targetHost = tunnel.sshHost.lowercased()
            let targetPort = tunnel.sshPort
            let isShared = savedHosts.contains { other in
                guard other.id != hostID, let otherTunnel = other.sshTunnel else { return false }
                return otherTunnel.sshHost.lowercased() == targetHost && otherTunnel.sshPort == targetPort
            }
            if !isShared {
                SSHTunnelKeyStore.clearPinnedFingerprint(host: tunnel.sshHost, port: tunnel.sshPort)
            }
        }
        savedHosts.removeAll { $0.id == hostID }
        deletedTombstones[hostID] = Date()
        trimTombstones(&deletedTombstones)
        ScreenSharingCredentialStore.deletePassword(for: hostID)
        SSHTunnelKeyStore.deleteSSHPassword(for: hostID)
        persistTombstones()
        persistSavedHosts()
    }

    public func savedPassword(for hostID: UUID) -> String? {
        ScreenSharingCredentialStore.loadPassword(for: hostID)
    }

    /// Merges remote iCloud hosts with local hosts while respecting tombstones and keeping
    /// the most recently connected (tie-broken by `updatedAt`) metadata for matching IDs.
    public func mergeCloudHosts(_ remoteHosts: [SavedScreenSharingHost], remoteDeleted: Set<UUID>) {
        let now = Date()
        let mapped = Dictionary(uniqueKeysWithValues: remoteDeleted.map { ($0, now) })
        mergeCloudHosts(remoteHosts, remoteTombstones: mapped)
    }

    public func mergeCloudHosts(_ remoteHosts: [SavedScreenSharingHost], remoteTombstones: [UUID: Date]) {
        for (id, date) in remoteTombstones {
            if let existing = deletedTombstones[id] {
                if date > existing { deletedTombstones[id] = date }
            } else {
                deletedTombstones[id] = date
            }
        }
        trimTombstones(&deletedTombstones)
        persistTombstones()

        var byID: [UUID: SavedScreenSharingHost] = [:]
        for host in savedHosts where deletedTombstones[host.id] == nil {
            byID[host.id] = host
        }
        for remote in remoteHosts where deletedTombstones[remote.id] == nil {
            if let local = byID[remote.id] {
                let localConnected = local.lastConnected ?? .distantPast
                let remoteConnected = remote.lastConnected ?? .distantPast
                if remoteConnected != localConnected {
                    if remoteConnected > localConnected {
                        byID[remote.id] = remote
                    }
                } else {
                    let localUpdated = local.updatedAt ?? .distantPast
                    let remoteUpdated = remote.updatedAt ?? .distantPast
                    if remoteUpdated > localUpdated {
                        byID[remote.id] = remote
                    }
                }
            } else {
                byID[remote.id] = remote
            }
        }

        let merged = byID.values.sorted {
            let lhsConnected = $0.lastConnected ?? .distantPast
            let rhsConnected = $1.lastConnected ?? .distantPast
            if lhsConnected != rhsConnected {
                return lhsConnected > rhsConnected
            }
            return ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast)
        }
        if merged != savedHosts {
            savedHosts = merged
            persistLocallyOnly()
        }
    }

    private func matches(saved: SavedScreenSharingHost, nearby: DiscoveredRFBHost) -> Bool {
        if let svc = saved.bonjourServiceName, !svc.isEmpty,
           svc.caseInsensitiveCompare(nearby.displayName) == .orderedSame {
            return true
        }
        if saved.hostname.caseInsensitiveCompare(nearby.hostname) == .orderedSame {
            return true
        }
        if let ip = nearby.resolvedIP, saved.hostname == ip {
            return true
        }
        return false
    }

    private func loadSavedHosts() {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([SavedScreenSharingHost].self, from: data) else {
            savedHosts = []
            return
        }
        savedHosts = decoded.filter { deletedTombstones[$0.id] == nil }
    }

    private func decodeTombstones(from data: Data) -> [UUID: Date] {
        if let map = try? JSONDecoder().decode([UUID: Date].self, from: data) {
            return map
        }
        if let legacy = try? JSONDecoder().decode([UUID].self, from: data) {
            return Dictionary(uniqueKeysWithValues: legacy.map { ($0, Date.distantPast) })
        }
        return [:]
    }

    private func trimTombstones(_ map: inout [UUID: Date]) {
        guard map.count > Self.maxTombstones else { return }
        let newestFirst = map.sorted { $0.value > $1.value }
        map = Dictionary(uniqueKeysWithValues: newestFirst.prefix(Self.maxTombstones).map { ($0.key, $0.value) })
    }

    private func loadTombstones() {
        guard let data = defaults.data(forKey: tombstonesKey) else {
            deletedTombstones = [:]
            return
        }
        deletedTombstones = decodeTombstones(from: data)
        trimTombstones(&deletedTombstones)
    }

    private func persistTombstones() {
        trimTombstones(&deletedTombstones)
        if let data = try? JSONEncoder().encode(deletedTombstones) {
            defaults.set(data, forKey: tombstonesKey)
            if iCloudSyncEnabled, let cloudStore {
                cloudStore.set(data, forKey: tombstonesKey)
            }
        }
    }

    private func persistLocallyOnly() {
        if let encoded = try? JSONEncoder().encode(savedHosts) {
            defaults.set(encoded, forKey: defaultsKey)
        }
    }

    private func persistSavedHosts() {
        persistLocallyOnly()
        if iCloudSyncEnabled {
            pushToCloud()
        }
    }

    private func pushToCloud() {
        guard let cloudStore else { return }
        if let encoded = try? JSONEncoder().encode(savedHosts) {
            cloudStore.set(encoded, forKey: defaultsKey)
        }
        trimTombstones(&deletedTombstones)
        if let tombData = try? JSONEncoder().encode(deletedTombstones) {
            cloudStore.set(tombData, forKey: tombstonesKey)
        }
        cloudStore.synchronize()
    }

    private func pullFromCloud() {
        guard let cloudStore else { return }
        cloudStore.synchronize()
        let remoteHosts: [SavedScreenSharingHost]
        if let data = cloudStore.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([SavedScreenSharingHost].self, from: data) {
            remoteHosts = decoded
        } else {
            remoteHosts = []
        }
        let remoteTombstones: [UUID: Date]
        if let tData = cloudStore.data(forKey: tombstonesKey) {
            remoteTombstones = decodeTombstones(from: tData)
        } else {
            remoteTombstones = [:]
        }
        if !remoteHosts.isEmpty || !remoteTombstones.isEmpty {
            mergeCloudHosts(remoteHosts, remoteTombstones: remoteTombstones)
        }
    }

    private func observeCloudChanges() {
        guard let cloudStore else { return }
        let relevantKeys: Set<String> = [defaultsKey, tombstonesKey]
        let validReasons: Set<Int> = [
            NSUbiquitousKeyValueStoreServerChange,
            NSUbiquitousKeyValueStoreInitialSyncChange,
            NSUbiquitousKeyValueStoreAccountChange
        ]
        cloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloudStore,
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo else { return }
            if let reason = userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int,
               !validReasons.contains(reason) {
                return
            }
            if let changedKeys = userInfo[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String],
               !changedKeys.contains(where: { relevantKeys.contains($0) }) {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.iCloudSyncEnabled else { return }
                self.pullFromCloud()
            }
        }
    }
}

import Foundation
import SharedModels
import SharedProtocol
import SharedUtilities
import SwiftUI

struct MacConnectionPreferences: Codable, Equatable {
    var displayModeRaw = DisplayMappingEngine.DisplayMode.fitDisplay.rawValue
    var keepsDisplayShortcutsLocal = true
    var quickActionID = "none"
    /// Per-host overrides (nil inherits the global setting).
    var prefersViewOnly: Bool?
    var clipboardEnabled: Bool?
    var preferredQualityPresetRaw: String?
    /// Website-edition opt-in: request HEVC 4:4:4 chroma subsampling when supported.
    var textSharpnessEnabled = false
    /// Website-edition opt-in: preferred virtual display profile preset raw value.
    var virtualDisplayPresetRaw: String?
    /// Website-edition opt-in: forward system shortcuts (⌘Tab, ⌘Space, ⌃←/→) via CGEventTap.
    var systemShortcutCaptureEnabled = false

    init(
        displayModeRaw: String = DisplayMappingEngine.DisplayMode.fitDisplay.rawValue,
        keepsDisplayShortcutsLocal: Bool = true,
        quickActionID: String = "none",
        prefersViewOnly: Bool? = nil,
        clipboardEnabled: Bool? = nil,
        preferredQualityPresetRaw: String? = nil,
        textSharpnessEnabled: Bool = false,
        virtualDisplayPresetRaw: String? = nil,
        systemShortcutCaptureEnabled: Bool = false
    ) {
        self.displayModeRaw = displayModeRaw
        self.keepsDisplayShortcutsLocal = keepsDisplayShortcutsLocal
        self.quickActionID = quickActionID
        self.prefersViewOnly = prefersViewOnly
        self.clipboardEnabled = clipboardEnabled
        self.preferredQualityPresetRaw = preferredQualityPresetRaw
        self.textSharpnessEnabled = textSharpnessEnabled
        self.virtualDisplayPresetRaw = virtualDisplayPresetRaw
        self.systemShortcutCaptureEnabled = systemShortcutCaptureEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        displayModeRaw = try container.decodeIfPresent(String.self, forKey: .displayModeRaw)
            ?? DisplayMappingEngine.DisplayMode.fitDisplay.rawValue
        keepsDisplayShortcutsLocal = try container.decodeIfPresent(Bool.self, forKey: .keepsDisplayShortcutsLocal) ?? true
        quickActionID = try container.decodeIfPresent(String.self, forKey: .quickActionID) ?? "none"
        prefersViewOnly = try container.decodeIfPresent(Bool.self, forKey: .prefersViewOnly)
        clipboardEnabled = try container.decodeIfPresent(Bool.self, forKey: .clipboardEnabled)
        preferredQualityPresetRaw = try container.decodeIfPresent(String.self, forKey: .preferredQualityPresetRaw)
        textSharpnessEnabled = try container.decodeIfPresent(Bool.self, forKey: .textSharpnessEnabled) ?? false
        virtualDisplayPresetRaw = try container.decodeIfPresent(String.self, forKey: .virtualDisplayPresetRaw)
        systemShortcutCaptureEnabled = try container.decodeIfPresent(Bool.self, forKey: .systemShortcutCaptureEnabled) ?? false
    }

    var preferredQualityPreset: StreamQualityPreset? {
        get { preferredQualityPresetRaw.flatMap(StreamQualityPreset.init(rawValue:)) }
        set { preferredQualityPresetRaw = newValue?.rawValue }
    }

    var virtualDisplayPreset: VirtualDisplayProfilePreset? {
        get { virtualDisplayPresetRaw.flatMap(VirtualDisplayProfilePreset.init(rawValue:)) }
        set { virtualDisplayPresetRaw = newValue?.rawValue }
    }

    func resolvedViewOnly(fallback: Bool) -> Bool {
        if !MacDistributionPolicy.allowsRemoteChanges { return true }
        return prefersViewOnly ?? fallback
    }

    func resolvedClipboardEnabled(fallback: Bool) -> Bool {
        if !MacDistributionPolicy.allowsRemoteChanges { return false }
        return clipboardEnabled ?? fallback
    }

    func resolvedQualityPreset(fallback: StreamQualityPreset, supportsUltra: Bool) -> StreamQualityPreset {
        let candidate = preferredQualityPreset ?? fallback
        return MacStreamingQualityPolicy.sanitizedPreset(candidate, supportsUltra: supportsUltra)
    }
}

/// Local preferences only. Never stores tokens, credentials or remote content.
struct MacConnectionPreferenceStore {
    var defaults: UserDefaults = .standard
    private let prefix = "vampcontrol.connection.preferences."

    func load(for key: String) -> MacConnectionPreferences {
        if let data = defaults.data(forKey: prefix + key),
           var value = try? JSONDecoder().decode(MacConnectionPreferences.self, from: data) {
            if DisplayMappingEngine.DisplayMode(rawValue: value.displayModeRaw) == nil {
                value.displayModeRaw = DisplayMappingEngine.DisplayMode.fitDisplay.rawValue
            }
            if let raw = value.preferredQualityPresetRaw, StreamQualityPreset(rawValue: raw) == nil {
                value.preferredQualityPresetRaw = nil
            }
            if let raw = value.virtualDisplayPresetRaw, VirtualDisplayProfilePreset(rawValue: raw) == nil {
                value.virtualDisplayPresetRaw = nil
            }
            return value
        }
        var value = MacConnectionPreferences()
        // Seed existing installations once from their previous global preference.
        if let raw = defaults.string(forKey: "client.displayMode"),
           DisplayMappingEngine.DisplayMode(rawValue: raw) != nil {
            value.displayModeRaw = raw
        }
        return value
    }

    func save(_ value: MacConnectionPreferences, for key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: prefix + key)
    }

    static func assistantKey(address: String) -> String {
        guard let url = URLComponents(string: address), let host = url.host else {
            return "assistant:" + address.lowercased()
        }
        return "assistant:\(url.scheme?.lowercased() ?? "http")://\(host.lowercased()):\(url.port ?? (url.scheme == "https" ? 443 : 80))"
    }
}

/// Target descriptor for multi-window detachable sessions via `WindowGroup(for:)`.
struct MacSessionWindowTarget: Codable, Hashable, Sendable {
    var hostID: UUID?
    var hostName: String?
    var displayID: String?
    var kind: Kind = .hosts
    /// Makes each ⌘N window a distinct `WindowGroup(for:)` value; without it SwiftUI
    /// deduped identical `.hosts` targets and allowed at most one extra window.
    var instanceID: UUID?

    enum Kind: String, Codable, Hashable, Sendable {
        case hosts
        case syncSession
        case screenSharing
    }
}

/// Focused commands published by whichever session view is currently key.
struct MacSessionFocusedActions {
    var canScreenshot = false
    var canOpenTerminal = false
    var canChooseApp = false
    var canSendCommandTab = false
    var captureScreenshot: (() -> Void)?
    var openTerminal: (() -> Void)?
    var chooseApp: (() -> Void)?
    var sendCommandTab: (() -> Void)?
}

private struct RemoteDisplayModeFocusKey: FocusedValueKey {
    typealias Value = Binding<String>
}
private struct RemoteDisplayShortcutsFocusKey: FocusedValueKey {
    typealias Value = Bool
}
private struct RemoteFloatsOnTopFocusKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}
private struct CycleRemoteDisplayFocusKey: FocusedValueKey {
    typealias Value = (Int) -> Void
}
private struct SessionActionsFocusKey: FocusedValueKey {
    typealias Value = MacSessionFocusedActions
}
extension FocusedValues {
    var remoteDisplayMode: Binding<String>? {
        get { self[RemoteDisplayModeFocusKey.self] }
        set { self[RemoteDisplayModeFocusKey.self] = newValue }
    }
    var keepsDisplayShortcutsLocal: Bool? {
        get { self[RemoteDisplayShortcutsFocusKey.self] }
        set { self[RemoteDisplayShortcutsFocusKey.self] = newValue }
    }
    var remoteFloatsOnTop: Binding<Bool>? {
        get { self[RemoteFloatsOnTopFocusKey.self] }
        set { self[RemoteFloatsOnTopFocusKey.self] = newValue }
    }
    var cycleRemoteDisplay: ((Int) -> Void)? {
        get { self[CycleRemoteDisplayFocusKey.self] }
        set { self[CycleRemoteDisplayFocusKey.self] = newValue }
    }
    var sessionActions: MacSessionFocusedActions? {
        get { self[SessionActionsFocusKey.self] }
        set { self[SessionActionsFocusKey.self] = newValue }
    }
}

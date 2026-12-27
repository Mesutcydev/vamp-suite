import SharedModels
import SharedProtocol
import SharedUtilities
import XCTest

final class MacConnectionPreferencesTests: XCTestCase {
    func testMigrationIsolationAndPersistence() {
        let suite = "MacConnectionPreferencesTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(DisplayMappingEngine.DisplayMode.fillScreen.rawValue, forKey: "client.displayMode")
        let store = MacConnectionPreferenceStore(defaults: defaults)
        var a = store.load(for: "fp:first")
        XCTAssertEqual(a.displayModeRaw, DisplayMappingEngine.DisplayMode.fillScreen.rawValue)
        a.displayModeRaw = DisplayMappingEngine.DisplayMode.actualSize.rawValue
        a.keepsDisplayShortcutsLocal = false
        a.quickActionID = "screenshot"
        a.prefersViewOnly = true
        a.clipboardEnabled = false
        a.preferredQualityPreset = .quality
        a.textSharpnessEnabled = true
        a.virtualDisplayPreset = .laptop16x10
        a.systemShortcutCaptureEnabled = true
        store.save(a, for: "fp:first")
        XCTAssertEqual(MacConnectionPreferenceStore(defaults: defaults).load(for: "fp:first"), a)
        let b = store.load(for: "fp:second")
        XCTAssertEqual(b.displayModeRaw, DisplayMappingEngine.DisplayMode.fillScreen.rawValue)
        XCTAssertTrue(b.keepsDisplayShortcutsLocal)
        XCTAssertEqual(b.quickActionID, "none")
        XCTAssertNil(b.prefersViewOnly)
        XCTAssertNil(b.clipboardEnabled)
        XCTAssertNil(b.preferredQualityPreset)
        XCTAssertFalse(b.textSharpnessEnabled)
        XCTAssertNil(b.virtualDisplayPreset)
        XCTAssertFalse(b.systemShortcutCaptureEnabled)
    }

    func testLegacyThreeFieldJSONDecodesWithDefaults() throws {
        let suite = "MacConnectionPreferencesTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyJSON = #"{"displayModeRaw":"actualSize","keepsDisplayShortcutsLocal":false,"quickActionID":"terminal"}"#
        defaults.set(Data(legacyJSON.utf8), forKey: "vampcontrol.connection.preferences.legacy")

        let loaded = MacConnectionPreferenceStore(defaults: defaults).load(for: "legacy")
        XCTAssertEqual(loaded.displayModeRaw, DisplayMappingEngine.DisplayMode.actualSize.rawValue)
        XCTAssertFalse(loaded.keepsDisplayShortcutsLocal)
        XCTAssertEqual(loaded.quickActionID, "terminal")
        XCTAssertNil(loaded.prefersViewOnly)
        XCTAssertNil(loaded.clipboardEnabled)
        XCTAssertNil(loaded.preferredQualityPreset)
        XCTAssertFalse(loaded.textSharpnessEnabled)
        XCTAssertFalse(loaded.systemShortcutCaptureEnabled)
    }

    func testMalformedStorageAndUnknownModeFallBackToFit() {
        let suite = "MacConnectionPreferencesTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacConnectionPreferenceStore(defaults: defaults)
        defaults.set(Data("bad".utf8), forKey: "vampcontrol.connection.preferences.host")
        XCTAssertEqual(store.load(for: "host"), MacConnectionPreferences())
        var invalid = MacConnectionPreferences()
        invalid.displayModeRaw = "future-mode"
        invalid.preferredQualityPresetRaw = "future-quality"
        invalid.virtualDisplayPresetRaw = "future-display"
        store.save(invalid, for: "host")
        let loaded = store.load(for: "host")
        XCTAssertEqual(loaded.displayModeRaw, DisplayMappingEngine.DisplayMode.fitDisplay.rawValue)
        XCTAssertNil(loaded.preferredQualityPresetRaw)
        XCTAssertNil(loaded.virtualDisplayPresetRaw)
    }

    func testResolvedQualityFallsBackWhenUltraUnentitled() {
        var prefs = MacConnectionPreferences()
        prefs.preferredQualityPreset = .ultra
        XCTAssertEqual(prefs.resolvedQualityPreset(fallback: .balanced, supportsUltra: false), .quality)
        XCTAssertEqual(prefs.resolvedQualityPreset(fallback: .balanced, supportsUltra: true), .ultra)
    }

    func testAssistantIdentityIgnoresPathAndCredentialsButSeparatesPorts() {
        XCTAssertEqual(MacConnectionPreferenceStore.assistantKey(address: "http://MAC.local:9575/"),
                       MacConnectionPreferenceStore.assistantKey(address: "http://mac.local:9575/path?token=test"))
        XCTAssertNotEqual(MacConnectionPreferenceStore.assistantKey(address: "http://mac.local:9575"),
                          MacConnectionPreferenceStore.assistantKey(address: "http://mac.local:9576"))
    }
}

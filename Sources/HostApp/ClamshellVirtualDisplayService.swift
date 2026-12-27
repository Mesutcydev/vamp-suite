import Foundation
import SharedProtocol
#if os(macOS)
import CoreGraphics
import IOKit.pwr_mgt
import OSLog
#endif

/// Creates an optional virtual display (including adaptive aspect-ratio/HiDPI profiles
/// matching iPad, iPhone, iPhone Duo, 16:9, 16:10, and Ultrawide clients) and holds
/// clamshell-friendly wake assertions during active streaming sessions on non-sandboxed
/// (Website) Vamp Sync builds.
///
/// Compiled out completely in App Store builds (`VAMP_APP_STORE`).
@MainActor
final class ClamshellVirtualDisplayService: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var activeDisplayID: UInt32?
    @Published private(set) var activeProfile: VirtualDisplayProfilePreset = .widescreen16x9
    /// Preset the host menu chose; used whenever the display is activated without an
    /// explicit preset (toggle on, launch restore, session start).
    var preferredPreset: VirtualDisplayProfilePreset = .widescreen16x9
    @Published private(set) var activePixelSize: (width: Int, height: Int) = (3840, 2160)
    @Published private(set) var activeScaleFactor: Double = 2.0
    @Published private(set) var lastStatusMessage: String?

    /// Thread-safe capability probe callable from non-MainActor contexts (e.g. `HostProductMode`).
    nonisolated static var isSupportedNonIsolated: Bool {
        #if os(macOS) && !VAMP_APP_STORE
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil else {
            return false
        }
        return NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
        #else
        return false
        #endif
    }

    static var isSupported: Bool {
        isSupportedNonIsolated
    }

    #if os(macOS) && !VAMP_APP_STORE
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop", category: "VirtualDisplay")
    private var virtualDisplayRef: NSObject?
    private var hasActiveStreamingSession = false
    private nonisolated(unsafe) var systemSleepAssertionID: IOPMAssertionID = 0
    private nonisolated(unsafe) var displaySleepAssertionID: IOPMAssertionID = 0
    #endif

    func setEnabled(_ enabled: Bool) {
        if enabled {
            activate()
        } else {
            deactivate()
        }
    }

    /// Ties sleep assertions to active streaming sessions so an idle Mac with virtual
    /// display enabled is not held awake indefinitely when no client is connected.
    func setStreamingSessionActive(_ active: Bool) {
        #if os(macOS) && !VAMP_APP_STORE
        hasActiveStreamingSession = active
        if active && isActive {
            acquireClamshellAssertions()
        } else if !active {
            releaseClamshellAssertions()
        }
        #endif
    }

    func activate(preset: VirtualDisplayProfilePreset? = nil) {
        let preset = preset ?? preferredPreset
        let request = VirtualDisplayProfileRequest(
            sessionID: UUID(),
            preset: preset,
            pixelWidth: preset.defaultPixelWidth,
            pixelHeight: preset.defaultPixelHeight,
            scaleFactor: preset.defaultScaleFactor,
            refreshRate: preset.defaultRefreshRate,
            hiDPI: true
        )
        _ = applyProfile(request)
    }

    /// Creates or reconfigures the virtual display to match an adaptive client profile.
    @discardableResult
    func applyProfile(_ rawRequest: VirtualDisplayProfileRequest) -> VirtualDisplayProfileResult {
        #if os(macOS) && !VAMP_APP_STORE
        let request = rawRequest.sanitized
        guard Self.isSupported else {
            lastStatusMessage = "Virtual display isn’t available in this build."
            return VirtualDisplayProfileResult(
                requestID: request.requestID,
                sessionID: request.sessionID,
                accepted: false,
                reason: "Virtual display is not supported in this build."
            )
        }

        // Reuse the existing virtual display when possible, updating its mode list in place.
        if let existing = virtualDisplayRef,
           applySettings(to: existing, for: request),
           let existingID = Self.readDisplayID(from: existing),
           existingID != 0 {
            activeDisplayID = existingID
            activeProfile = request.preset
            activePixelSize = (request.pixelWidth, request.pixelHeight)
            activeScaleFactor = request.scaleFactor
            isActive = true
            if hasActiveStreamingSession {
                acquireClamshellAssertions()
            }
            let hiDPILabel = request.hiDPI ? " HiDPI" : ""
            lastStatusMessage = "Virtual display active (\(request.preset.displayName), \(request.pixelWidth)×\(request.pixelHeight)\(hiDPILabel))."
            logger.info("Reconfigured virtual display id=\(existingID, privacy: .public) preset=\(request.preset.rawValue, privacy: .public) \(request.pixelWidth)×\(request.pixelHeight)")
            return VirtualDisplayProfileResult(
                requestID: request.requestID,
                sessionID: request.sessionID,
                accepted: true,
                displayID: String(existingID),
                appliedPixelWidth: request.pixelWidth,
                appliedPixelHeight: request.pixelHeight,
                appliedScaleFactor: request.scaleFactor
            )
        }

        // Otherwise build a fresh virtual display sized for the requested profile.
        virtualDisplayRef = nil
        guard let (display, displayID) = createVirtualDisplay(for: request) else {
            activeDisplayID = nil
            isActive = false
            releaseClamshellAssertions()
            lastStatusMessage = "Couldn’t create virtual display on this Mac."
            return VirtualDisplayProfileResult(
                requestID: request.requestID,
                sessionID: request.sessionID,
                accepted: false,
                reason: "macOS declined to create or configure the virtual display."
            )
        }

        virtualDisplayRef = display
        activeDisplayID = displayID
        activeProfile = request.preset
        activePixelSize = (request.pixelWidth, request.pixelHeight)
        activeScaleFactor = request.scaleFactor
        isActive = true
        if hasActiveStreamingSession {
            acquireClamshellAssertions()
        }
        let hiDPILabel = request.hiDPI ? " HiDPI" : ""
        lastStatusMessage = "Virtual display active (\(request.preset.displayName), \(request.pixelWidth)×\(request.pixelHeight)\(hiDPILabel))."
        logger.info("Activated virtual display id=\(displayID, privacy: .public) preset=\(request.preset.rawValue, privacy: .public) \(request.pixelWidth)×\(request.pixelHeight)")
        return VirtualDisplayProfileResult(
            requestID: request.requestID,
            sessionID: request.sessionID,
            accepted: true,
            displayID: String(displayID),
            appliedPixelWidth: request.pixelWidth,
            appliedPixelHeight: request.pixelHeight,
            appliedScaleFactor: request.scaleFactor
        )
        #else
        return VirtualDisplayProfileResult(
            requestID: rawRequest.requestID,
            sessionID: rawRequest.sessionID,
            accepted: false,
            reason: "Virtual display is unavailable in App Store builds."
        )
        #endif
    }

    func deactivate() {
        #if os(macOS) && !VAMP_APP_STORE
        guard isActive || virtualDisplayRef != nil else { return }
        virtualDisplayRef = nil
        activeDisplayID = nil
        releaseClamshellAssertions()
        isActive = false
        lastStatusMessage = nil
        logger.info("Deactivated clamshell virtual display")
        #endif
    }

    deinit {
        #if os(macOS) && !VAMP_APP_STORE
        if systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
        }
        if displaySleepAssertionID != 0 {
            IOPMAssertionRelease(displaySleepAssertionID)
        }
        #endif
    }

    #if os(macOS) && !VAMP_APP_STORE
    private static func safeSetValue(_ value: Any?, forKey key: String, on object: NSObject) -> Bool {
        guard !key.isEmpty else { return false }
        let setterName = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
        guard object.responds(to: NSSelectorFromString(setterName)) else {
            return false
        }
        object.setValue(value, forKey: key)
        return true
    }

    private static func readDisplayID(from object: NSObject) -> UInt32? {
        let sel = NSSelectorFromString("displayID")
        guard object.responds(to: sel),
              let id = (object.value(forKey: "displayID") as? NSNumber)?.uint32Value,
              id != 0 else {
            return nil
        }
        return id
    }

    private func createVirtualDisplay(for request: VirtualDisplayProfileRequest) -> (NSObject, UInt32)? {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return nil
        }

        let maxW = UInt32(max(request.pixelWidth, 3840))
        let maxH = UInt32(max(request.pixelHeight, 2160))
        // Keep physical dimensions proportional to the requested aspect ratio (~14" diagonal).
        let aspect = Double(request.pixelWidth) / Double(max(1, request.pixelHeight))
        let heightMm = (355.0 / sqrt(aspect * aspect + 1.0)).rounded()
        let widthMm = (heightMm * aspect).rounded()

        let descriptor = descriptorClass.init()
        guard Self.safeSetValue("Vamp Virtual Display", forKey: "name", on: descriptor),
              Self.safeSetValue(NSNumber(value: maxW), forKey: "maxPixelsWide", on: descriptor),
              Self.safeSetValue(NSNumber(value: maxH), forKey: "maxPixelsHigh", on: descriptor),
              Self.safeSetValue(NSValue(size: NSSize(width: widthMm, height: heightMm)), forKey: "sizeInMillimeters", on: descriptor),
              Self.safeSetValue(NSNumber(value: UInt32(0x5641)), forKey: "vendorID", on: descriptor),
              Self.safeSetValue(NSNumber(value: UInt32(0x4D50)), forKey: "productID", on: descriptor),
              Self.safeSetValue(NSNumber(value: UInt32(0x0001)), forKey: "serialNum", on: descriptor),
              Self.safeSetValue(DispatchQueue.main, forKey: "queue", on: descriptor) else {
            logger.error("CGVirtualDisplayDescriptor missing expected setters on this macOS version")
            return nil
        }

        let initDisplaySel = NSSelectorFromString("initWithDescriptor:")
        guard displayClass.instancesRespond(to: initDisplaySel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitDisplayFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> Unmanaged<AnyObject>?

        guard let allocIMP = class_getMethodImplementation(object_getClass(displayClass), NSSelectorFromString("alloc")),
              let initIMP = class_getMethodImplementation(displayClass, initDisplaySel) else {
            return nil
        }
        let allocFn = unsafeBitCast(allocIMP, to: AllocFn.self)
        let initFn = unsafeBitCast(initIMP, to: InitDisplayFn.self)
        guard let rawAllocated = allocFn(displayClass, NSSelectorFromString("alloc")),
              let initialized = initFn(rawAllocated.toOpaque(), initDisplaySel, descriptor),
              let displayObj = initialized.takeRetainedValue() as? NSObject else {
            return nil
        }

        guard let displayID = Self.readDisplayID(from: displayObj) else {
            logger.error("CGVirtualDisplay returned invalid displayID (0)")
            return nil
        }

        guard applySettings(to: displayObj, for: request) else {
            logger.error("CGVirtualDisplay applySettings: failed for id=\(displayID, privacy: .public)")
            return nil
        }

        return (displayObj, displayID)
    }

    private func applySettings(to displayObj: NSObject, for request: VirtualDisplayProfileRequest) -> Bool {
        guard let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            return false
        }

        let initModeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let applySel = NSSelectorFromString("applySettings:")
        guard modeClass.instancesRespond(to: initModeSel),
              displayObj.responds(to: applySel),
              let modeAllocIMP = class_getMethodImplementation(object_getClass(modeClass), NSSelectorFromString("alloc")),
              let modeInitIMP = class_getMethodImplementation(modeClass, initModeSel),
              let applyIMP = class_getMethodImplementation(type(of: displayObj), applySel) else {
            return false
        }

        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
        typealias ApplySettingsFn = @convention(c) (AnyObject, Selector, AnyObject) -> ObjCBool
        let modeAlloc = unsafeBitCast(modeAllocIMP, to: AllocFn.self)
        let modeInit = unsafeBitCast(modeInitIMP, to: InitModeFn.self)
        let applyFn = unsafeBitCast(applyIMP, to: ApplySettingsFn.self)

        // Primary mode matches the requested logical dimensions (scaled down when HiDPI is enabled
        // because CGVirtualDisplaySettings.hiDPI doubles the backing pixel buffer automatically).
        let scale = request.hiDPI ? max(1.0, request.scaleFactor) : 1.0
        let primaryLogicalW = UInt32(max(320, Int((Double(request.pixelWidth) / scale).rounded())))
        let primaryLogicalH = UInt32(max(240, Int((Double(request.pixelHeight) / scale).rounded())))
        let hz = request.refreshRate

        var candidateModes: [(UInt32, UInt32, Double)] = [
            (primaryLogicalW, primaryLogicalH, hz),
            (1920, 1080, 60.0),
            (1728, 1117, 60.0),
            (1512, 982, 60.0),
            (1280, 720, 60.0)
        ]
        // Deduplicate while preserving the requested mode as primary.
        var seen = Set<String>()
        candidateModes = candidateModes.filter { mode in
            let key = "\(mode.0)x\(mode.1)@\(Int(mode.2.rounded()))"
            return seen.insert(key).inserted
        }

        var modes: [AnyObject] = []
        for (w, h, rate) in candidateModes {
            if let allocated = modeAlloc(modeClass, NSSelectorFromString("alloc")),
               let mode = modeInit(allocated.toOpaque(), initModeSel, w, h, rate)?.takeRetainedValue() {
                modes.append(mode)
            }
        }
        guard !modes.isEmpty else { return false }

        let settings = settingsClass.init()
        guard Self.safeSetValue(NSNumber(value: UInt32(request.hiDPI ? 1 : 0)), forKey: "hiDPI", on: settings),
              Self.safeSetValue(modes, forKey: "modes", on: settings) else {
            return false
        }

        return applyFn(displayObj, applySel, settings).boolValue
    }

    private func acquireClamshellAssertions() {
        if systemSleepAssertionID == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Vamp Sync virtual display keeping Mac awake for active streaming session" as CFString,
                &systemSleepAssertionID
            )
        }
        if displaySleepAssertionID == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypeNoDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Vamp Sync virtual display preventing display sleep during active stream" as CFString,
                &displaySleepAssertionID
            )
        }
    }

    private func releaseClamshellAssertions() {
        if systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
            systemSleepAssertionID = 0
        }
        if displaySleepAssertionID != 0 {
            IOPMAssertionRelease(displaySleepAssertionID)
            displaySleepAssertionID = 0
        }
    }
    #endif
}

import Foundation
#if os(macOS)
import CoreGraphics
import IOKit.pwr_mgt
import OSLog
#endif

/// Creates an optional virtual display and holds clamshell-friendly wake assertions on
/// non-sandboxed (Website) Vamp Sync builds so closing a MacBook lid keeps rendering
/// full-screen video instead of freezing or sleeping.
///
/// Compiled out completely in App Store builds (`VAMP_APP_STORE`).
@MainActor
final class ClamshellVirtualDisplayService: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var activeDisplayID: UInt32?
    @Published private(set) var lastStatusMessage: String?

    static var isSupported: Bool {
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

    #if os(macOS) && !VAMP_APP_STORE
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop", category: "VirtualDisplay")
    private var virtualDisplayRef: AnyObject?
    private var systemSleepAssertionID: IOPMAssertionID = 0
    private var displaySleepAssertionID: IOPMAssertionID = 0
    #endif

    func setEnabled(_ enabled: Bool) {
        if enabled {
            activate()
        } else {
            deactivate()
        }
    }

    func activate() {
        #if os(macOS) && !VAMP_APP_STORE
        guard !isActive else { return }
        guard Self.isSupported else {
            lastStatusMessage = "Virtual display isn’t available in this build."
            return
        }

        guard let display = createVirtualDisplay() else {
            lastStatusMessage = "Couldn’t create virtual display on this Mac."
            return
        }

        virtualDisplayRef = display
        let rawID = (display.value(forKey: "displayID") as? NSNumber)?.uint32Value
        activeDisplayID = rawID
        acquireClamshellAssertions()
        isActive = true
        lastStatusMessage = "Virtual display active (1920×1080 HiDPI)."
        logger.info("Activated clamshell virtual display id=\(rawID ?? 0, privacy: .public)")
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
    private func createVirtualDisplay() -> NSObject? {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            return nil
        }

        let descriptor = descriptorClass.init()
        descriptor.setValue("Vamp Virtual Display", forKey: "name")
        descriptor.setValue(NSNumber(value: UInt32(3840)), forKey: "maxPixelsWide")
        descriptor.setValue(NSNumber(value: UInt32(2160)), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: NSSize(width: 344, height: 194)), forKey: "sizeInMillimeters")
        descriptor.setValue(NSNumber(value: UInt32(0x5641)), forKey: "vendorID")
        descriptor.setValue(NSNumber(value: UInt32(0x4D50)), forKey: "productID")
        descriptor.setValue(NSNumber(value: UInt32(0x0001)), forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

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

        let initModeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let applySel = NSSelectorFromString("applySettings:")
        if modeClass.instancesRespond(to: initModeSel),
           displayObj.responds(to: applySel),
           let modeAllocIMP = class_getMethodImplementation(object_getClass(modeClass), NSSelectorFromString("alloc")),
           let modeInitIMP = class_getMethodImplementation(modeClass, initModeSel) {
            typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
            let modeAlloc = unsafeBitCast(modeAllocIMP, to: AllocFn.self)
            let modeInit = unsafeBitCast(modeInitIMP, to: InitModeFn.self)

            let candidateModes: [(UInt32, UInt32, Double)] = [
                (1920, 1080, 60.0),
                (1728, 1117, 60.0),
                (1512, 982, 60.0),
                (1280, 720, 60.0)
            ]
            var modes: [AnyObject] = []
            for (w, h, hz) in candidateModes {
                if let allocated = modeAlloc(modeClass, NSSelectorFromString("alloc")),
                   let mode = modeInit(allocated.toOpaque(), initModeSel, w, h, hz)?.takeRetainedValue() {
                    modes.append(mode)
                }
            }

            if !modes.isEmpty {
                let settings = settingsClass.init()
                settings.setValue(NSNumber(value: UInt32(1)), forKey: "hiDPI")
                settings.setValue(modes, forKey: "modes")
                _ = displayObj.perform(applySel, with: settings)
            }
        }

        return displayObj
    }

    private func acquireClamshellAssertions() {
        if systemSleepAssertionID == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Vamp Sync virtual display keeping Mac awake for lid-closed streaming" as CFString,
                &systemSleepAssertionID
            )
        }
        if displaySleepAssertionID == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypeNoDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Vamp Sync virtual display preventing display sleep" as CFString,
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

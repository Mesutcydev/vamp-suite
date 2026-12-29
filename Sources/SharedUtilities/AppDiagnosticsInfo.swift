import Foundation
import SharedModels

/// What is running, on what: the first thing a report has to answer. No names, no identifiers.
public enum AppDiagnosticsInfo {
    public static var current: [String: String] {
        let info = Bundle.main.infoDictionary
        let process = ProcessInfo.processInfo
        return [
            "version": info?["CFBundleShortVersionString"] as? String ?? "unknown",
            "build": info?["CFBundleVersion"] as? String ?? "unknown",
            "channel": info?["VampDistributionChannel"] as? String ?? "unknown",
            "os": process.operatingSystemVersionString,
            "model": hardwareModel,
            "protocol": "\(RemoteDesktopConstants.protocolVersion)",
            "lowPowerMode": process.isLowPowerModeEnabled ? "on" : "off",
            "thermalState": ["nominal", "fair", "serious", "critical"][min(max(process.thermalState.rawValue, 0), 3)]
        ]
    }

    private static var hardwareModel: String {
        #if os(macOS)
        let name = "hw.model"
        #else
        let name = "hw.machine"
        #endif
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: bytes)
    }
}

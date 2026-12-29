import Permissions
import SharedModels
import SharedProtocol
import SharedUtilities
import XCTest
@testable import ClientiOS
@testable import Discovery

/// "Why can't I reach my Mac?" has to be answerable from the exported report, so each way a
/// connection can fail must give its own verdict on the device and leave its own line on the Mac.
final class ConnectionDiagnosticsTests: XCTestCase {
    private let paired = String(repeating: "a1", count: 32)
    private let other = String(repeating: "b2", count: 32)

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [EventLogItem] = []
        func add(_ item: EventLogItem) { lock.withLock { items.append(item) } }
        var messages: [String] { lock.withLock { items.map(\.message) } }
    }

    private func makeHost(log: Log, fingerprint: String?) throws -> (BonjourSignalingService, UInt16, UInt16) {
        let host = BonjourSignalingService()
        host.onDiagnostic = { log.add($0) }
        _ = host.receiveMessages()
        let port = try host.startListening(port: 0)
        let securePort = try fingerprint.map { try host.startTLSListening(pin: $0, port: 0) } ?? closedPort()
        return (host, port, securePort)
    }

    private func closedPort() throws -> UInt16 {
        let service = BonjourSignalingService()
        defer { service.stopListening() }
        return try service.startListening(port: 0)
    }

    func testPairedMacIsReady() async throws {
        let log = Log()
        let (host, port, securePort) = try makeHost(log: log, fingerprint: paired)
        defer { host.stopListening() }
        let result = await MacReachability.check(host: "127.0.0.1", port: port, securePort: securePort, fingerprint: paired, timeout: 2)
        XCTAssertEqual(result, .ready)
        try await waitFor("A device reached this Mac", in: log)
    }

    func testUnpairedMacIsReadyToPair() async throws {
        let (host, port, securePort) = try makeHost(log: Log(), fingerprint: paired)
        defer { host.stopListening() }
        let result = await MacReachability.check(host: "127.0.0.1", port: port, securePort: securePort, fingerprint: nil, timeout: 2)
        XCTAssertEqual(result, .readyToPair)
    }

    /// The Mac's key changed since pairing: the device says so, and the Mac's own log does too.
    func testChangedIdentityIsNamedOnBothSides() async throws {
        let log = Log()
        let (host, port, securePort) = try makeHost(log: log, fingerprint: other)
        defer { host.stopListening() }
        let result = await MacReachability.check(host: "127.0.0.1", port: port, securePort: securePort, fingerprint: paired, timeout: 2)
        XCTAssertEqual(result, .differentIdentity)
        try await waitFor("A device could not complete the encrypted handshake. It may remember an older identity of this Mac", in: log)
    }

    func testClosedEncryptedPortIsNamed() async throws {
        let (host, port, securePort) = try makeHost(log: Log(), fingerprint: nil)
        defer { host.stopListening() }
        let result = await MacReachability.check(host: "127.0.0.1", port: port, securePort: securePort, fingerprint: paired, timeout: 2)
        XCTAssertEqual(result, .encryptedPortClosed)
    }

    func testMacWithoutSyncRunningIsNamed() async throws {
        let result = await MacReachability.check(host: "127.0.0.1", port: try closedPort(), securePort: try closedPort(), fingerprint: paired, timeout: 2)
        XCTAssertEqual(result, .notListening)
    }

    /// 192.0.2.0/24 is reserved for documentation: nothing ever answers there.
    func testUnreachableAddressIsNamed() async throws {
        let result = await MacReachability.check(host: "192.0.2.1", port: 9471, securePort: 9473, fingerprint: paired, timeout: 1)
        XCTAssertEqual(result, .noAnswer)
    }

    func testClocksThatDisagreeAreNamedInTheLog() async throws {
        let log = Log()
        let (host, port, _) = try makeHost(log: log, fingerprint: paired)
        defer { host.stopListening() }
        let client = BonjourSignalingService()
        client.identityService = CryptoIdentityService(tag: "test.diagnostics.\(UUID().uuidString)")
        defer { client.disconnect(); client.identityService?.deleteKeyPair() }
        _ = client.receiveMessages()
        try await client.connect(host: "127.0.0.1", port: port)
        try await client.sendSignalingMessage(VersionedSignalingMessage(envelope: SignalingEnvelope(
            protocolVersion: RemoteDesktopConstants.protocolVersion,
            sentAt: Date().addingTimeInterval(-300),
            sessionID: nil,
            sender: SignalingPeer(id: UUID(), role: .client),
            event: .hostKeyRequest(HostKeyRequestMessage(nonce: Data(repeating: 7, count: 32)))
        )))
        try await waitFor("Refused a message: the two devices' clocks do not agree. Turn on automatic date and time on both", in: log)
    }

    /// The Mac was fine and the app said to open Vamp Sync: Tailscale was off on the phone.
    func testTailscaleOffIsToldApartFromAMacThatIsOff() {
        typealias Interface = VampDistributionPolicy.NetworkInterface
        let wifi = Interface(name: "en0", address: [192, 168, 1, 8], netmask: [255, 255, 255, 0], isUp: true)
        let tailscale = Interface(name: "utun4", address: [100, 90, 1, 2], isUp: true)
        for host in ["100.101.2.3", "mini.tail1234.ts.net", "Mini.Tail1234.TS.net."] {
            XCTAssertTrue(VampDistributionPolicy.isTailscaleOff(for: host, interfaces: [wifi]), host)
            XCTAssertFalse(VampDistributionPolicy.isTailscaleOff(for: host, interfaces: [wifi, tailscale]), host)
        }
        for host in ["192.168.1.9", "mini.local", "100.1.2.3", "notts.net"] {
            XCTAssertFalse(VampDistributionPolicy.isTailscaleOff(for: host, interfaces: [wifi]), host)
        }
    }

    /// A peer hammering the port must not push the history out of the log.
    func testARepeatedLineIsWrittenOnce() {
        let log = Log()
        let service = BonjourSignalingService()
        service.onDiagnostic = { log.add($0) }
        for index in 0..<500 { service.note(.warning, "Turned a device away", metadata: ["from": "10.0.0.\(index)"]) }
        service.note(.info, "Something else")
        XCTAssertEqual(log.messages, ["Turned a device away", "Something else"])
    }

    func testDeniedLocalNetworkSaysWhereToTurnItOn() {
        XCTAssertTrue(bonjourPublishFailureMessage(-65570).contains("Local Network"))
        XCTAssertTrue(bonjourPublishFailureMessage(-65537).contains("-65537"))
    }

    private func waitFor(_ message: String, in log: Log, timeout: TimeInterval = 4) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !log.messages.contains(message) {
            guard Date() < deadline else { return XCTFail("Missing “\(message)” in \(log.messages)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testTimeLimitHoldsWhenTheOperationIgnoresCancellation() async throws {
        let start = Date()
        do {
            try await withTimeout(seconds: 0.2) {
                await withCheckedContinuation { done in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() }
                }
            }
            XCTFail("The operation is slower than its limit")
        } catch RemoteDesktopError.timeout {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let value = try await withTimeout(seconds: 5) { 7 }
        XCTAssertEqual(value, 7)
    }
}

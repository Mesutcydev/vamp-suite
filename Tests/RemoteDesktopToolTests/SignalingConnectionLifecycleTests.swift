import XCTest
@testable import Discovery

/// The host must release a signaling connection the moment its peer hangs up.
/// Network.framework only drops a connection's handlers once it is cancelled, and
/// the host's state handler captures the connection, so one that was merely closed
/// by the peer used to stay alive (socket and all) for the life of the app — and
/// the host kept reporting itself connected.
final class SignalingConnectionLifecycleTests: XCTestCase {
    func testHostReleasesConnectionWhenPeerHangsUp() async throws {
        let host = BonjourSignalingService()
        _ = host.receiveMessages()
        let port = try host.startListening(port: 0)
        defer { host.stopListening() }

        let client = BonjourSignalingService()
        _ = client.receiveMessages()
        try await client.connect(host: "127.0.0.1", port: port)

        try await waitUntil("host sees the client") { host.isConnected }

        client.disconnect()

        try await waitUntil("host releases the closed connection") { !host.isConnected }
    }

    /// Nothing listens while Sync restarts. That must fail at once: the reconnect loop tries
    /// every saved address, and used to spend ten seconds on each refusal.
    func testRefusedConnectionFailsWithoutWaitingForTheTimeout() async throws {
        let closed = BonjourSignalingService()
        let port = try closed.startListening(port: 0)
        closed.stopListening()
        try await Task.sleep(nanoseconds: 200_000_000)

        let client = BonjourSignalingService()
        let started = Date()
        do {
            try await client.connect(host: "127.0.0.1", port: port)
            XCTFail("Connected to a closed port")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        }
    }

    private func waitUntil(
        _ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

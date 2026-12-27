import XCTest
@testable import TransportWebRTC

final class NoiseIKHandshakeTests: XCTestCase {

    func testInitiatorAndResponderDeriveSameDirectionalKeysAndPayloads() throws {
        let initiatorStatic = NoiseIKHandshake.KeyPair()
        let responderStatic = NoiseIKHandshake.KeyPair()

        let start = try NoiseIKHandshake.initiate(
            localStatic: initiatorStatic,
            remoteStaticPublicKey: responderStatic.publicKeyData,
            payload: Data("hello host".utf8)
        )
        let response = try NoiseIKHandshake.respond(
            localStatic: responderStatic,
            expectedInitiatorStaticPublicKey: initiatorStatic.publicKeyData,
            message: start.message,
            payload: Data("hello client".utf8)
        )
        var initiatorState = start.state
        let initiatorResult = try initiatorState.finish(response: response.message)
        let responderKeys = response.state.finish()

        XCTAssertEqual(initiatorResult.keys, responderKeys)
        XCTAssertEqual(response.payload, Data("hello host".utf8))
        XCTAssertEqual(initiatorResult.payload, Data("hello client".utf8))
        XCTAssertEqual(initiatorResult.keys.handshakeHash, responderKeys.handshakeHash)
        XCTAssertEqual(initiatorResult.keys.initiatorToResponder.count, 32)
        XCTAssertEqual(initiatorResult.keys.responderToInitiator.count, 32)
        XCTAssertNotEqual(initiatorResult.keys.initiatorToResponder, initiatorResult.keys.responderToInitiator)
    }

    func testResponderRejectsUnexpectedInitiatorStaticKey() throws {
        let initiatorStatic = NoiseIKHandshake.KeyPair()
        let otherStatic = NoiseIKHandshake.KeyPair()
        let responderStatic = NoiseIKHandshake.KeyPair()
        let start = try NoiseIKHandshake.initiate(
            localStatic: initiatorStatic,
            remoteStaticPublicKey: responderStatic.publicKeyData
        )
        XCTAssertThrowsError(try NoiseIKHandshake.respond(
            localStatic: responderStatic,
            expectedInitiatorStaticPublicKey: otherStatic.publicKeyData,
            message: start.message
        )) { error in
            XCTAssertEqual(error as? NoiseIKHandshake.Error, .unexpectedInitiatorStaticKey)
        }
    }

    func testTamperedResponseFailsAuthentication() throws {
        let initiatorStatic = NoiseIKHandshake.KeyPair()
        let responderStatic = NoiseIKHandshake.KeyPair()
        let start = try NoiseIKHandshake.initiate(
            localStatic: initiatorStatic,
            remoteStaticPublicKey: responderStatic.publicKeyData
        )
        let response = try NoiseIKHandshake.respond(
            localStatic: responderStatic,
            expectedInitiatorStaticPublicKey: initiatorStatic.publicKeyData,
            message: start.message
        )
        var tampered = response.message.bytes
        tampered[tampered.count - 1] ^= 0xFF
        var initiatorState = start.state
        XCTAssertThrowsError(try initiatorState.finish(response: .init(bytes: tampered)))
    }

    func testInitiatorUsingWrongResponderStaticKeyDoesNotComplete() throws {
        let initiatorStatic = NoiseIKHandshake.KeyPair()
        let responderStatic = NoiseIKHandshake.KeyPair()
        let wrongResponder = NoiseIKHandshake.KeyPair()
        let start = try NoiseIKHandshake.initiate(
            localStatic: initiatorStatic,
            remoteStaticPublicKey: wrongResponder.publicKeyData
        )
        XCTAssertThrowsError(try NoiseIKHandshake.respond(
            localStatic: responderStatic,
            expectedInitiatorStaticPublicKey: initiatorStatic.publicKeyData,
            message: start.message
        ))
    }
}

import SharedModels
import XCTest

final class MacDistributionPolicyTests: XCTestCase {
    func testTailnetDestinationsAreDetected() {
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("100.101.102.103"))
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("mac.tailnet.ts.net"))
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("mac.tailnet.ts.net."))
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("fd7a:115c:a1e0::1"))
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("[fd7a:115c:a1e0::1]"))
    }

    func testIPv4MappedIPv6TailnetAddressesAreDetected() {
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("::ffff:100.90.80.2"))
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("[::ffff:100.64.0.1]"))
        XCTAssertFalse(MacDistributionPolicy.isTailnetDestination("::ffff:192.168.1.20"))
    }

    func testResolvedAddressesDetectTailnetBehindLANLookingHostname() {
        let tailnetIPv4: [UInt8] = [100, 88, 12, 4]
        let mappedTailnetIPv6: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 100, 88, 12, 4]
        let lanIPv4: [UInt8] = [192, 168, 1, 20]

        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("mac.home", resolvedAddresses: [tailnetIPv4]))
        XCTAssertTrue(MacDistributionPolicy.isTailnetDestination("mac.home", resolvedAddresses: [mappedTailnetIPv6]))
        XCTAssertFalse(MacDistributionPolicy.isTailnetDestination("mac.home", resolvedAddresses: [lanIPv4]))
    }

    func testLANDestinationsAreNotTailnet() {
        XCTAssertFalse(MacDistributionPolicy.isTailnetDestination("192.168.1.20"))
        XCTAssertFalse(MacDistributionPolicy.isTailnetDestination("100.20.1.1"))
        XCTAssertFalse(MacDistributionPolicy.isTailnetDestination("mac.local"))
    }

    func testAppStorePolicyBlocksResolvedTailnetForAppWindowStreaming() {
        let storePolicy = VampDistributionPolicy(
            bundleIdentifier: VampDistributionPolicy.controlMacBundleIdentifier,
            distributionChannel: "app-store",
            isSandboxed: true
        )
        let interfaces = [
            VampDistributionPolicy.NetworkInterface(
                name: "en0",
                address: [192, 168, 1, 10],
                netmask: [255, 255, 255, 0],
                isUp: true
            )
        ]

        XCTAssertFalse(storePolicy.allowsAppWindowStreaming(
            toHost: "mac.home",
            resolvedAddresses: [[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 100, 80, 1, 2]],
            interfaces: interfaces
        ))
        XCTAssertTrue(storePolicy.allowsAppWindowStreaming(
            toHost: "mac.home",
            resolvedAddresses: [[192, 168, 1, 20]],
            interfaces: interfaces
        ))
    }
}

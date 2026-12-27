import XCTest

final class MacAssistantKeyMappingTests: XCTestCase {
    func testArrowKeysUseAssistantWireNames() {
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 123), "left")
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 124), "right")
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 125), "down")
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 126), "up")
    }

    func testNavigationKeysUseAssistantWireNames() {
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 117), "forward_delete")
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 116), "page_up")
        XCTAssertEqual(MacAssistantKeyMapping.name(for: 121), "page_down")
    }

    func testUnknownKeyCodeIsNotForwardedAsNamedKey() {
        XCTAssertNil(MacAssistantKeyMapping.name(for: 0))
    }

    func testScreenAIKeyMappingCoversCommonKeysAndNeverFallsBackToEscape() {
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "return"), 36)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "Enter"), 36)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "tab"), 48)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "space"), 49)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "backspace"), 51)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "escape"), 53)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "page-down"), 121)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "arrow up"), 126)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "f5"), 96)
        XCTAssertEqual(MacScreenAIKeyMapping.keyCode(for: "a"), 0)

        // Unknown keys must return nil, never Escape (53).
        XCTAssertNil(MacScreenAIKeyMapping.keyCode(for: "super_hyper_unknown"))
        XCTAssertNil(MacScreenAIKeyMapping.keyCode(for: ""))
    }
}

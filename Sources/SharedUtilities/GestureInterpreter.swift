import Foundation
import SharedModels

/// Pure-logic interpreter that converts iOS touch gestures into `InputCommand` values.
/// Isolated from UIKit/SwiftUI gesture recognizers — those call into this.
public struct GestureInterpreter: Sendable {

    /// The display being targeted.
    public var displayID: String

    /// Coordinate mapper for the current viewport.
    public var mapper: ViewportCoordinateMapper

    public init(displayID: String, mapper: ViewportCoordinateMapper) {
        self.displayID = displayID
        self.mapper = mapper
    }

    // MARK: - Tap → Click

    /// Single tap at a view-space point → left click at display-local position (absolute mode)
    /// or at the supplied location (relative mode, nil location means click-in-place).
    public func tap(at viewPoint: DesktopPoint) -> InputCommand? {
        switch mapper.interactionMode {
        case .absolute:
            guard let displayLocal = mapper.viewToDisplayLocal(viewPoint) else { return nil }
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .click,
                location: displayLocal,
                displayID: displayID
            ))
        case .relative:
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .click,
                location: nil
            ))
        }
    }

    /// Double tap → double-click.
    public func doubleTap(at viewPoint: DesktopPoint) -> InputCommand? {
        switch mapper.interactionMode {
        case .absolute:
            guard let displayLocal = mapper.viewToDisplayLocal(viewPoint) else { return nil }
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .doubleClick,
                location: displayLocal,
                displayID: displayID
            ))
        case .relative:
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .doubleClick,
                location: nil
            ))
        }
    }

    /// Two-finger tap → right-click.
    public func twoFingerTap(at viewPoint: DesktopPoint) -> InputCommand? {
        switch mapper.interactionMode {
        case .absolute:
            guard let displayLocal = mapper.viewToDisplayLocal(viewPoint) else { return nil }
            return .pointerButton(PointerButtonCommand(
                button: .right,
                action: .click,
                location: displayLocal,
                displayID: displayID
            ))
        case .relative:
            return .pointerButton(PointerButtonCommand(
                button: .right,
                action: .click,
                location: nil
            ))
        }
    }

    /// Three-finger tap → middle-click.
    public func threeFingerTap(at viewPoint: DesktopPoint) -> InputCommand? {
        switch mapper.interactionMode {
        case .absolute:
            guard let displayLocal = mapper.viewToDisplayLocal(viewPoint) else { return nil }
            return .pointerButton(PointerButtonCommand(
                button: .middle,
                action: .click,
                location: displayLocal,
                displayID: displayID
            ))
        case .relative:
            return .pointerButton(PointerButtonCommand(
                button: .middle,
                action: .click,
                location: nil
            ))
        }
    }

    // MARK: - Drag → Pointer Move

    /// Single-finger drag delta → pointer move (relative mode) or absolute move.
    public func drag(translation: DesktopPoint, currentViewPoint: DesktopPoint) -> InputCommand {
        switch mapper.interactionMode {
        case .absolute:
            if let displayLocal = mapper.viewToDisplayLocal(currentViewPoint) {
                return .pointerMove(PointerMoveCommand(
                    location: displayLocal,
                    displayID: displayID,
                    isAbsolute: true
                ))
            }
            // Outside the streamed content (letterbox/pillarbox): clamp to the
            // nearest content edge and STAY absolute, so the cursor tracks to the
            // edge instead of discontinuously jumping when switching to relative.
            let rect = mapper.fittedContentRect
            let clampedView = DesktopPoint(
                x: min(max(currentViewPoint.x, rect.origin.x), rect.origin.x + rect.size.width - 1),
                y: min(max(currentViewPoint.y, rect.origin.y), rect.origin.y + rect.size.height - 1)
            )
            if let edge = mapper.viewToDisplayLocal(clampedView) {
                return .pointerMove(PointerMoveCommand(
                    location: edge,
                    displayID: displayID,
                    isAbsolute: true
                ))
            }
            // Last-resort fallback to relative.
            let delta = mapper.viewDeltaToDisplayDelta(dx: translation.x, dy: translation.y)
            return .pointerMove(PointerMoveCommand(
                location: delta,
                displayID: displayID,
                isAbsolute: false
            ))
        case .relative:
            let delta = mapper.viewDeltaToDisplayDelta(dx: translation.x, dy: translation.y)
            return .pointerMove(PointerMoveCommand(
                location: delta,
                displayID: displayID,
                isAbsolute: false
            ))
        }
    }

    // MARK: - Drag Lock Scaffold

    /// Begin a drag-lock: mouse down at current position.
    public func dragLockBegin(at viewPoint: DesktopPoint) -> InputCommand? {
        switch mapper.interactionMode {
        case .absolute:
            guard let displayLocal = mapper.viewToDisplayLocal(viewPoint) else { return nil }
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .down,
                location: displayLocal,
                displayID: displayID
            ))
        case .relative:
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .down,
                location: nil
            ))
        }
    }

    /// End a drag-lock: mouse up.
    public func dragLockEnd(at viewPoint: DesktopPoint) -> InputCommand? {
        switch mapper.interactionMode {
        case .absolute:
            guard let displayLocal = mapper.viewToDisplayLocal(viewPoint) else { return nil }
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .up,
                location: displayLocal,
                displayID: displayID
            ))
        case .relative:
            return .pointerButton(PointerButtonCommand(
                button: .left,
                action: .up,
                location: nil
            ))
        }
    }

    // MARK: - Scroll

    /// Two-finger scroll: convert view-space scroll delta to scroll command.
    public func scroll(deltaX: Double, deltaY: Double) -> InputCommand {
        // Scale scroll deltas using the same display-to-view ratio
        let scaled = mapper.viewDeltaToDisplayDelta(dx: deltaX, dy: deltaY)
        return .scroll(ScrollCommand(
            deltaX: scaled.x,
            deltaY: scaled.y,
            isPrecise: true
        ))
    }

    // MARK: - Text & Key

    /// Send a text string.
    public func textInput(_ text: String) -> InputCommand {
        .text(TextInputCommand(text: text))
    }

    /// Send a key press with optional modifiers.
    public func keyPress(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags = []) -> InputCommand {
        .key(KeyCommand(keyCode: keyCode, action: action, modifiers: modifiers))
    }
}

/// Splits a composed draft into what the Mac can accept, in order: runs of text, and `nil` for a
/// press of Return. The host refuses a whole text command that is over 2,000 characters or holds
/// a control character, and SCTP / host Unicode buffers bound UTF-8 and UTF-16 byte lengths so
/// emoji/ZWJ runs never exceed transport or injection limits.
public enum ComposedDraft {
    public static let defaultMaxCharacters = 2_000
    public static let defaultMaxUTF8Bytes = 4_096
    public static let defaultMaxUTF16Bytes = 4_096

    /// Distinguishes an originally empty draft from one whose entire content was stripped
    /// (e.g. control characters / attachment placeholders only) vs a valid sendable draft.
    public enum DraftPreparation: Equatable, Sendable {
        case empty
        case emptyAfterStripping
        case ready(steps: [String?], strippedScalarCount: Int)

        public var steps: [String?] {
            if case .ready(let steps, _) = self { return steps }
            return []
        }

        public var isEmptyAfterStripping: Bool {
            if case .emptyAfterStripping = self { return true }
            return false
        }

        public var hasSendableSteps: Bool {
            if case .ready(let steps, _) = self { return !steps.isEmpty }
            return false
        }
    }

    public static func prepare(
        _ draft: String,
        maxRun: Int = defaultMaxCharacters,
        maxUTF8Bytes: Int = defaultMaxUTF8Bytes,
        maxUTF16Bytes: Int = defaultMaxUTF16Bytes
    ) -> DraftPreparation {
        guard !draft.isEmpty else { return .empty }

        let charLimit = max(1, maxRun)
        let utf8Limit = max(1, maxUTF8Bytes)
        let utf16ByteLimit = max(2, maxUTF16Bytes)

        var steps: [String?] = []
        var strippedScalars = 0
        let lines = draft.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index, line) in lines.enumerated() {
            if index > 0 { steps.append(nil) }
            // Keep tab; drop other control characters, DEL, and the attachment placeholder.
            var allowedScalars = String.UnicodeScalarView()
            allowedScalars.reserveCapacity(line.unicodeScalars.count)
            for scalar in line.unicodeScalars {
                if scalar.value == 9 || (scalar.value >= 32 && scalar.value != 127 && scalar.value != 0xFFFC) {
                    allowedScalars.append(scalar)
                } else {
                    strippedScalars += 1
                }
            }

            let sanitizedLine = String(allowedScalars)
            guard !sanitizedLine.isEmpty else { continue }

            var chunk = ""
            var chunkChars = 0
            var chunkUTF8Bytes = 0
            var chunkUTF16Bytes = 0

            for character in sanitizedLine {
                let charUTF8Bytes = character.utf8.count
                let charUTF16Bytes = character.utf16.count * MemoryLayout<UInt16>.size

                let wouldExceed = chunkChars > 0 && (
                    chunkChars + 1 > charLimit
                        || chunkUTF8Bytes + charUTF8Bytes > utf8Limit
                        || chunkUTF16Bytes + charUTF16Bytes > utf16ByteLimit
                )
                if wouldExceed {
                    steps.append(chunk)
                    chunk.removeAll(keepingCapacity: true)
                    chunkChars = 0
                    chunkUTF8Bytes = 0
                    chunkUTF16Bytes = 0
                }

                chunk.append(character)
                chunkChars += 1
                chunkUTF8Bytes += charUTF8Bytes
                chunkUTF16Bytes += charUTF16Bytes

                // Flush immediately if a single grapheme cluster already filled/exceeded a limit.
                if chunkChars >= charLimit
                    || chunkUTF8Bytes >= utf8Limit
                    || chunkUTF16Bytes >= utf16ByteLimit {
                    steps.append(chunk)
                    chunk.removeAll(keepingCapacity: true)
                    chunkChars = 0
                    chunkUTF8Bytes = 0
                    chunkUTF16Bytes = 0
                }
            }

            if !chunk.isEmpty {
                steps.append(chunk)
            }
        }

        if steps.isEmpty {
            return .emptyAfterStripping
        }
        return .ready(steps: steps, strippedScalarCount: strippedScalars)
    }

    public static func steps(
        for draft: String,
        maxRun: Int = defaultMaxCharacters,
        maxUTF8Bytes: Int = defaultMaxUTF8Bytes,
        maxUTF16Bytes: Int = defaultMaxUTF16Bytes
    ) -> [String?] {
        prepare(
            draft,
            maxRun: maxRun,
            maxUTF8Bytes: maxUTF8Bytes,
            maxUTF16Bytes: maxUTF16Bytes
        ).steps
    }
}

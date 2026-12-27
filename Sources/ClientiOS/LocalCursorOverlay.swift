import SharedProtocol
import SwiftUI

/// One historical pointer sample for the client-side laser trail. Positions are in the
/// video surface's view coordinates, the same space `LocalCursorModel.position` uses.
struct LocalCursorTrailSample {
    let point: CGPoint
    let time: TimeInterval
}

/// Local cursor overlay for cursorless-capture streams.
///
/// When the session negotiates `supportsCursorlessCapture`, the host omits the macOS
/// cursor from the encoded video. The client then draws the pointer itself, so cursor
/// and hover feedback are zero-round-trip: the pointer leads and the video follows,
/// instead of every movement waiting ~60–100 ms for a captured frame round trip.
///
/// Position is in the *video surface's* coordinate space — the same space the input
/// controllers already map touches in — so `AppStreamInputController`,
/// `RemoteInteractionViewModel`, and the Assistant path's controller each update it
/// from the exact points they are about to send.
@MainActor
final class LocalCursorModel: ObservableObject {
    /// Cursor position in view coordinates, or nil when hidden (no stream, cursor
    /// never placed yet, or the surface lost pointer ownership).
    @Published private(set) var position: CGPoint?
    /// Current semantic cursor shape synced from the host's `CursorStateMessage.cursorShape`.
    @Published private(set) var shape: CursorShape = .arrow
    /// Short history of recent cursor positions for the local laser-pointer trail.
    /// Never published on its own: every append coincides with a `position` publish,
    /// and the overlay redraws on its own timeline to fade the tail.
    private(set) var trail: [LocalCursorTrailSample] = []

    /// Trail points older than this are dropped by the overlay; the model keeps a
    /// bounded window so a long session never accumulates samples.
    static let trailLifetime: TimeInterval = 0.32
    private static let maximumTrailSamples = 32

    private var clampRect: CGRect = .zero
    private var viewSize: CGSize = .zero
    /// Double-precision position backing `position` so repeated sub-point relative/accelerated
    /// deltas accumulate accurately without rounding drift.
    private var precisePosition: (x: Double, y: Double)?

    private func recordTrailSample(_ point: CGPoint) {
        let now = Date().timeIntervalSinceReferenceDate
        trail.append(LocalCursorTrailSample(point: point, time: now))
        let cutoff = now - Self.trailLifetime
        if let firstFresh = trail.firstIndex(where: { $0.time >= cutoff }) {
            if firstFresh > 0 { trail.removeFirst(firstFresh) }
        } else {
            trail.removeAll()
        }
        if trail.count > Self.maximumTrailSamples {
            trail.removeFirst(trail.count - Self.maximumTrailSamples)
        }
    }

    func setSurface(size: CGSize, contentRect: CGRect) {
        guard contentRect.width > 0, contentRect.height > 0 else { return }
        viewSize = size
        clampRect = contentRect
        // Callers include view builders (a GeometryReader that maps the streamed content rect),
        // so an unconditional write here publishes during a view update: SwiftUI re-runs the
        // body, which calls this again, and the app spins at 100% CPU instead of drawing. An
        // `@Published` setter has no equality check of its own, so compare before assigning —
        // the same value must be a no-op.
        let next = position.map(clampToContent) ?? CGPoint(x: contentRect.midX, y: contentRect.midY)
        if position != next {
            position = next
            precisePosition = (Double(next.x), Double(next.y))
        }
    }

    /// Absolute placement: the exact view point a touch was mapped to. The cursor
    /// jumps there instantly; the video catches up on the next frame.
    func place(at viewPoint: CGPoint) {
        guard viewPoint.x.isFinite, viewPoint.y.isFinite else { return }
        let clamped = clampToContent(viewPoint)
        precisePosition = (Double(clamped.x), Double(clamped.y))
        if position != clamped {
            position = clamped
        }
        recordTrailSample(clamped)
    }

    /// Relative placement: a Bluetooth-mouse or trackpad delta that was already
    /// accelerated by `PointerDynamics`. `viewPointsPerDesktopPoint` converts the
    /// desktop-space delta into this surface's coordinate space using full Double
    /// precision so small accelerated deltas never drift.
    func moveRelative(dx: Double, dy: Double, viewPointsPerDesktopPoint: Double) {
        guard dx.isFinite, dy.isFinite,
              viewPointsPerDesktopPoint.isFinite, viewPointsPerDesktopPoint > 0 else { return }
        guard let current = precisePosition ?? position.map({ (Double($0.x), Double($0.y)) }) else { return }
        let rawX = current.x + dx * viewPointsPerDesktopPoint
        let rawY = current.y + dy * viewPointsPerDesktopPoint
        let clampedX: Double
        let clampedY: Double
        if clampRect.width > 0, clampRect.height > 0 {
            clampedX = min(max(rawX, Double(clampRect.minX)), Double(clampRect.maxX))
            clampedY = min(max(rawY, Double(clampRect.minY)), Double(clampRect.maxY))
        } else {
            clampedX = rawX
            clampedY = rawY
        }
        precisePosition = (clampedX, clampedY)
        let next = CGPoint(x: clampedX, y: clampedY)
        if position != next {
            position = next
        }
        recordTrailSample(next)
    }

    /// Updates the rendered cursor glyph to match a host-reported `CursorShape`.
    func updateShape(_ newShape: CursorShape) {
        if shape != newShape {
            shape = newShape
        }
    }

    /// Updates the rendered cursor glyph from a wire `CursorStateMessage.cursorShape` string.
    func updateShape(rawValue: String?) {
        let resolved = rawValue.flatMap(CursorShape.init(rawValue:)) ?? .arrow
        updateShape(resolved)
    }

    /// Applies host cursor state metadata (shape + visibility) without introducing
    /// round-trip position snap-back during active local pointer motion.
    func applyCursorState(_ message: CursorStateMessage) {
        if !message.isVisible {
            hide()
            return
        }
        updateShape(rawValue: message.cursorShape)
    }

    /// Hide (e.g. the stream target changed or the surface went interactive-nil).
    func hide() {
        position = nil
        precisePosition = nil
        trail.removeAll()
    }

    private func clampToContent(_ point: CGPoint) -> CGPoint {
        guard clampRect.width > 0, clampRect.height > 0 else { return point }
        return CGPoint(
            x: min(max(point.x, clampRect.minX), clampRect.maxX),
            y: min(max(point.y, clampRect.minY), clampRect.maxY))
    }
}

/// Renders the local zero-latency pointer glyph matching the host's reported cursor shape.
/// Solid dark fill with a crisp white outline and soft shadow keeps every shape readable over
/// both bright documents and dark terminals, with zero artificial animation lag.
struct LocalCursorOverlay: View {
    @ObservedObject var cursor: LocalCursorModel
    /// The video may be magnified, but the pointer glyph stays a stable screen-space size.
    var contentZoom: CGFloat = 1
    /// View points per Mac desktop point. A whole Mac desktop shrinks to about a
    /// quarter of its size on a phone; a fixed 18 pt arrow then read as four times
    /// the Mac's own pointer. The glyph follows the picture's scale instead, within
    /// readable limits, so it matches the desktop it points at.
    var pointsPerDesktopPoint: Double? = nil

    /// The macOS arrow is about 21 desktop points tall.
    static func glyphHeight(pointsPerDesktopPoint: Double?, zoom: CGFloat) -> CGFloat {
        guard let ppd = pointsPerDesktopPoint, ppd > 0 else { return 14 }
        return min(max(21 * CGFloat(ppd) * max(zoom, 1), 11), 22)
    }

    var body: some View {
        let height = Self.glyphHeight(pointsPerDesktopPoint: pointsPerDesktopPoint, zoom: contentZoom)
        let scale = 1 / max(contentZoom, 1)
        ZStack(alignment: .topLeading) {
            // Filler: the stack must fill the whole surface, and the glyph must anchor
            // top-leading so `offset` matches the video surface's coordinate space.
            Color.clear
            if let position = cursor.position {
                cursorGlyph(shape: cursor.shape, height: height)
                    .scaleEffect(scale, anchor: .topLeading)
                    .offset(
                        x: position.x - hotspotOffset(for: cursor.shape, height: height).x * scale,
                        y: position.y - hotspotOffset(for: cursor.shape, height: height).y * scale
                    )
                    .accessibilityHidden(true)
            }
        }
        // Purely visual: every touch must keep falling through to the gesture surface.
        // Deliberately no position animation: an 80 ms easeOut made the cursor lag behind motion.
        .allowsHitTesting(false)
    }

    private func hotspotOffset(for shape: CursorShape, height: CGFloat) -> CGPoint {
        switch shape {
        case .arrow:
            return CGPoint(x: height * 0.06, y: height * 0.05)
        case .ibeam:
            return CGPoint(x: height * 0.25, y: height * 0.50)
        case .pointingHand:
            return CGPoint(x: height * 0.32, y: height * 0.06)
        case .resizeLeftRight, .resizeUpDown, .closedHand, .openHand, .crosshair:
            return CGPoint(x: height * 0.50, y: height * 0.50)
        }
    }

    @ViewBuilder
    private func cursorGlyph(shape: CursorShape, height: CGFloat) -> some View {
        let stroke = max(0.75, height / 22)
        let shadowRadius = height / 14
        switch shape {
        case .arrow:
            let width = height * 2 / 3
            CursorArrowShape()
                .fill(Color.black)
                .overlay(CursorArrowShape().stroke(Color.white, lineWidth: stroke))
                .shadow(color: .black.opacity(0.3), radius: shadowRadius, x: 0, y: height / 30)
                .frame(width: width, height: height, alignment: .topLeading)

        case .ibeam:
            let width = height * 0.5
            CursorIBeamShape()
                .stroke(Color.white, style: StrokeStyle(lineWidth: stroke * 2.4, lineCap: .round, lineJoin: .round))
                .overlay(
                    CursorIBeamShape()
                        .stroke(Color.black, style: StrokeStyle(lineWidth: max(1.1, stroke * 1.25), lineCap: .round, lineJoin: .round))
                )
                .shadow(color: .black.opacity(0.28), radius: shadowRadius, x: 0, y: height / 30)
                .frame(width: width, height: height, alignment: .topLeading)

        case .pointingHand:
            symbolCursor(systemName: "hand.point.up.left.fill", size: height * 0.92, stroke: stroke)
                .frame(width: height, height: height, alignment: .topLeading)

        case .closedHand:
            symbolCursor(systemName: "hand.raised.fingers.spread.fill", size: height * 0.84, stroke: stroke)
                .scaleEffect(0.86)
                .frame(width: height, height: height, alignment: .center)

        case .openHand:
            symbolCursor(systemName: "hand.raised.fill", size: height * 0.9, stroke: stroke)
                .frame(width: height, height: height, alignment: .center)

        case .resizeLeftRight:
            CursorResizeHorizontalShape()
                .fill(Color.black)
                .overlay(CursorResizeHorizontalShape().stroke(Color.white, lineWidth: stroke))
                .shadow(color: .black.opacity(0.3), radius: shadowRadius, x: 0, y: height / 30)
                .frame(width: height, height: height, alignment: .center)

        case .resizeUpDown:
            CursorResizeHorizontalShape()
                .fill(Color.black)
                .overlay(CursorResizeHorizontalShape().stroke(Color.white, lineWidth: stroke))
                .rotationEffect(.degrees(90))
                .shadow(color: .black.opacity(0.3), radius: shadowRadius, x: 0, y: height / 30)
                .frame(width: height, height: height, alignment: .center)

        case .crosshair:
            CursorCrosshairShape()
                .stroke(Color.white, style: StrokeStyle(lineWidth: stroke * 2.4, lineCap: .round))
                .overlay(
                    CursorCrosshairShape()
                        .stroke(Color.black, style: StrokeStyle(lineWidth: max(1.1, stroke * 1.25), lineCap: .round))
                )
                .shadow(color: .black.opacity(0.25), radius: shadowRadius, x: 0, y: height / 30)
                .frame(width: height, height: height, alignment: .center)
        }
    }

    private func symbolCursor(systemName: String, size: CGFloat, stroke: CGFloat) -> some View {
        ZStack {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .scaleEffect(1.0 + stroke / max(size, 1) * 1.4)
            Image(systemName: systemName)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(.black)
        }
        .shadow(color: .black.opacity(0.3), radius: size / 14, x: 0, y: size / 30)
    }
}

private struct CursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width, h = rect.height
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: h * 0.72))
        path.addLine(to: CGPoint(x: w * 0.24, y: h * 0.56))
        path.addLine(to: CGPoint(x: w * 0.37, y: h * 0.87))
        path.addLine(to: CGPoint(x: w * 0.50, y: h * 0.81))
        path.addLine(to: CGPoint(x: w * 0.37, y: h * 0.51))
        path.addLine(to: CGPoint(x: w * 0.60, y: h * 0.49))
        path.closeSubpath()
        return path
    }
}

private struct CursorIBeamShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let midX = rect.midX
        let top = rect.minY + rect.height * 0.08
        let bottom = rect.maxY - rect.height * 0.08
        let serif = rect.width * 0.34
        path.move(to: CGPoint(x: midX, y: top))
        path.addLine(to: CGPoint(x: midX, y: bottom))
        path.move(to: CGPoint(x: midX - serif, y: top))
        path.addLine(to: CGPoint(x: midX + serif, y: top))
        path.move(to: CGPoint(x: midX - serif, y: bottom))
        path.addLine(to: CGPoint(x: midX + serif, y: bottom))
        return path
    }
}

private struct CursorResizeHorizontalShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width, h = rect.height
        let midY = h * 0.5
        let shaftHalf = h * 0.07
        let headHalf = h * 0.24
        let headX = w * 0.30
        let left = w * 0.05
        let right = w * 0.95

        path.move(to: CGPoint(x: left, y: midY))
        path.addLine(to: CGPoint(x: headX, y: midY - headHalf))
        path.addLine(to: CGPoint(x: headX, y: midY - shaftHalf))
        path.addLine(to: CGPoint(x: w - headX, y: midY - shaftHalf))
        path.addLine(to: CGPoint(x: w - headX, y: midY - headHalf))
        path.addLine(to: CGPoint(x: right, y: midY))
        path.addLine(to: CGPoint(x: w - headX, y: midY + headHalf))
        path.addLine(to: CGPoint(x: w - headX, y: midY + shaftHalf))
        path.addLine(to: CGPoint(x: headX, y: midY + shaftHalf))
        path.addLine(to: CGPoint(x: headX, y: midY + headHalf))
        path.closeSubpath()
        return path
    }
}

private struct CursorCrosshairShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let midX = rect.midX
        let midY = rect.midY
        let pad = rect.width * 0.12
        path.move(to: CGPoint(x: midX, y: pad))
        path.addLine(to: CGPoint(x: midX, y: rect.maxY - pad))
        path.move(to: CGPoint(x: pad, y: midY))
        path.addLine(to: CGPoint(x: rect.maxX - pad, y: midY))
        return path
    }
}
import SwiftUI

/// Client-side laser pointer: a glowing red dot with a short fading trail drawn at
/// the local cursor's surface position.
///
/// Purely visual and non-interactive. It reads `LocalCursorModel`, which sessions
/// already update from trackpad/gesture/hover motion, and never sends input to the
/// host or intercepts touches — `allowsHitTesting(false)` keeps every gesture
/// falling through to the control surface exactly as before. Turned off, the view
/// is not rendered at all, so ordinary sessions are untouched.
struct LaserPointerOverlay: View {
    @ObservedObject var cursor: LocalCursorModel
    /// The video may be magnified by the caller; the dot stays a stable screen-space
    /// size by dividing through this zoom (the caller rescales the whole overlay,
    /// matching how `LocalCursorOverlay` behaves).
    var contentZoom: CGFloat = 1

    private var screenScale: CGFloat { 1 / max(contentZoom, 1) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: cursor.position == nil)) { _ in
            Canvas { context, _ in
                let now = Date().timeIntervalSinceReferenceDate
                let lifetime = LocalCursorModel.trailLifetime
                let dotRadius = 7 * screenScale

                // Trail: soft blurred dots that shrink and fade with age.
                if !cursor.trail.isEmpty {
                    context.drawLayer { layer in
                        layer.addFilter(.blur(radius: 2.2 * screenScale))
                        for sample in cursor.trail {
                            let age = now - sample.time
                            guard age >= 0, age <= lifetime else { continue }
                            let fade = 1 - age / lifetime
                            let radius = dotRadius * (0.28 + 0.5 * fade)
                            let rect = CGRect(
                                x: sample.point.x - radius,
                                y: sample.point.y - radius,
                                width: radius * 2,
                                height: radius * 2
                            )
                            layer.fill(
                                Path(ellipseIn: rect),
                                with: .color(Color(red: 1, green: 0.12, blue: 0.1).opacity(0.55 * fade))
                            )
                        }
                    }
                }

                guard let point = cursor.position else { return }

                // Soft outer glow.
                let glowRadius = dotRadius * 1.6
                let glowRect = CGRect(
                    x: point.x - glowRadius,
                    y: point.y - glowRadius,
                    width: glowRadius * 2,
                    height: glowRadius * 2
                )
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: dotRadius * 1.15))
                    layer.fill(
                        Path(ellipseIn: glowRect),
                        with: .color(Color(red: 1, green: 0.1, blue: 0.08).opacity(0.9))
                    )
                }

                // Hot core with a white pin-point center.
                let coreRadius = dotRadius * 0.6
                let coreRect = CGRect(
                    x: point.x - coreRadius,
                    y: point.y - coreRadius,
                    width: coreRadius * 2,
                    height: coreRadius * 2
                )
                context.fill(
                    Path(ellipseIn: coreRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            Color.white,
                            Color(red: 1, green: 0.55, blue: 0.45),
                            Color(red: 1, green: 0.06, blue: 0.04)
                        ]),
                        center: point,
                        startRadius: 0,
                        endRadius: coreRadius
                    )
                )
                let pinRadius = dotRadius * 0.22
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: point.x - pinRadius,
                        y: point.y - pinRadius,
                        width: pinRadius * 2,
                        height: pinRadius * 2
                    )),
                    with: .color(.white.opacity(0.95))
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

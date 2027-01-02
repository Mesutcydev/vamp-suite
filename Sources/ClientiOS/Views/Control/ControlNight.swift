import SharedModels
import SharedProtocol
import SwiftUI

extension EnvironmentValues {
    /// True while the Night theme is on. Night is a dark appearance, so `colorScheme` is `.dark` too.
    @Entry var isNight = false
}

/// The moonlit room every Mac stands in: a wall with the shadow of a branch, and a desk.
/// The pictures differ only in where the leaves are, so fading between them makes the branch sway.
struct ControlNightRoom: View {
    var sways = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if sways, !reduceMotion, scenePhase == .active {
            PhaseAnimator(0..<4) { phase in
                ZStack {
                    ForEach(0..<4, id: \.self) { index in
                        Image("NightRoom\(index)").resizable().opacity(index == 0 || index == phase ? 1 : 0)
                    }
                }
            } animation: { _ in .easeInOut(duration: 3.2) }
        } else {
            Image("NightRoom0").resizable()
        }
    }
}

/// The Night theme's page behind lists and settings: the same room, dimmed until text reads on it.
struct ControlNightBackground: View {
    var body: some View {
        Color.black
            .overlay { ControlNightRoom().aspectRatio(ControlNightScene.size, contentMode: .fill).opacity(0.45) }
            .clipped()
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The Vamp mascot logo. Its eyes blink now and then, and stay shut while the Mac is away.
struct ControlSyncLogo: View {
    var isAwake = true
    var accessibilityName: LocalizedStringKey = "Vamp Control"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Head().fill(ControlDesign.ink, style: FillStyle(eoFill: true))
            Eyes().fill(ControlDesign.ink)
                .keyframeAnimator(initialValue: 1.0, repeating: isAwake && !reduceMotion && scenePhase == .active) { eyes, lid in
                    eyes.scaleEffect(y: isAwake ? lid : 0.25, anchor: UnitPoint(x: 0.5, y: 11.5 / 31))
                } keyframes: { _ in
                    LinearKeyframe(1, duration: 6)
                    CubicKeyframe(0.12, duration: 0.1)
                    CubicKeyframe(1, duration: 0.12)
                }
                .animation(.smooth, value: isAwake)
        }
        .frame(width: 42, height: 36)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName)
        .accessibilityAddTraits(.isHeader)
    }

    /// Both shapes use the website SVG's units, cropped to the logo: 36 x 31 from (2, 5).
    private static func path(in rect: CGRect, _ polygons: [[(CGFloat, CGFloat)]]) -> Path {
        var path = Path()
        for polygon in polygons { path.addLines(polygon.map { CGPoint(x: $0.0 - 2, y: $0.1 - 5) }); path.closeSubpath() }
        return path.applying(CGAffineTransform(scaleX: rect.width / 36, y: rect.height / 31))
    }
    private struct Head: Shape {
        func path(in rect: CGRect) -> Path {
            ControlSyncLogo.path(in: rect, [
                [(8, 5), (32, 5), (38, 11), (38, 28), (28, 28), (25, 36), (20, 28), (15, 36), (12, 28), (2, 28), (2, 11)],
                [(10, 11), (8, 13), (8, 22), (32, 22), (32, 13), (30, 11)]
            ])
        }
    }
    private struct Eyes: Shape {
        func path(in rect: CGRect) -> Path {
            ControlSyncLogo.path(in: rect, [[(12, 15), (18, 15), (18, 18), (12, 18)], [(22, 15), (28, 15), (28, 18), (22, 18)]])
        }
    }
}

// MARK: - The scene

/// Measurements of the rendered pictures, in the points of the 390 x 844 scene they were made for.
enum ControlNightScene {
    static let size = CGSize(width: 390, height: 844)
    /// The Macs' pictures keep only this strip of the scene.
    static let strip = CGRect(x: 0, y: 160, width: 390, height: 400)

    /// A cut-out of one Mac with its own shadow.
    struct Picture {
        let name: String
        /// The screen's corners in the scene: top left, top right, bottom right, bottom left. A Mac mini has none.
        var screen: [CGPoint] = []
        /// The part to show when the Mac is a small picture in the drawer.
        let portrait: CGRect
        /// Where the camera looks when this Mac is picked, and where its button goes.
        let aim: CGPoint
        let button: CGPoint
        /// Where a tap picks it.
        let touch: CGRect
        /// Its power light, lit in the picture and put out while the Mac is offline.
        let light: CGPoint?

        init(_ name: String, screen: [(CGFloat, CGFloat)] = [], portrait: CGRect, aim: CGPoint, button: CGPoint? = nil, touch: CGRect, light: CGPoint? = nil) {
            self.name = name
            self.screen = screen.map { CGPoint(x: $0.0 * size.width, y: $0.1 * size.height) }
            self.portrait = portrait
            self.aim = aim
            self.button = button ?? CGPoint(x: self.screen.map(\.x).reduce(0, +) / 4, y: self.screen.map(\.y).reduce(0, +) / 4)
            self.touch = touch
            self.light = light
        }
    }

    private static let display: [(CGFloat, CGFloat)] = [(0.07214, 0.24032), (0.85241, 0.24265), (0.84247, 0.44061), (0.0824, 0.43707)]
    private static let onDesk = CGPoint(x: 176, y: 296)
    private static let backTouch = CGRect(x: 0, y: 196, width: 350, height: 270)

    /// At the back of the desk. A Mac mini brings a display along when nothing else stands there.
    static func back(_ shape: ControlMacShape) -> Picture {
        switch shape {
        case .studio: Picture("NightStudio", screen: display, portrait: CGRect(x: 0, y: 180, width: 358, height: 322), aim: onDesk, touch: backTouch, light: CGPoint(x: 96, y: 471))
        case .mini: Picture("NightMini", screen: display, portrait: .zero, aim: onDesk, touch: backTouch, light: CGPoint(x: 207.3, y: 488.5))
        case .iMac: Picture("NightiMac", screen: [(0.12125, 0.24714), (0.80277, 0.24922), (0.7952, 0.42236), (0.12913, 0.41936)], portrait: CGRect(x: 30, y: 186, width: 336, height: 270), aim: onDesk, touch: backTouch)
        case .laptop: laptopAlone
        case .display: Picture("NightDisplay", screen: display, portrait: CGRect(x: 14, y: 186, width: 350, height: 280), aim: onDesk, touch: backTouch)
        }
    }
    /// The only Mac on the desk.
    static let laptopAlone = Picture("NightLaptop", screen: [(0.2685, 0.35559), (0.84254, 0.3685), (0.81994, 0.54599), (0.24575, 0.52828)],
                                     portrait: CGRect(x: 40, y: 282, width: 310, height: 268), aim: CGPoint(x: 205, y: 380),
                                     touch: CGRect(x: 40, y: 290, width: 310, height: 240))
    /// The mini by itself, close up: only for the drawer.
    static let miniCloseUp = Picture("NightMiniSolo", portrait: CGRect(x: 66, y: 320, width: 260, height: 228), aim: .zero, button: .zero, touch: .zero, light: CGPoint(x: 275.7, y: 485.4))

    static func small(_ shape: ControlMacShape) -> Picture {
        switch shape {
        case .mini: miniCloseUp
        case .laptop: laptopAlone
        default: back(shape)
        }
    }

    struct Place: Identifiable {
        let mac: ControlDesk.Mac
        let picture: Picture
        var id: String { mac.id }
    }

    /// One Mac alone is seen close up. Several stand like on a real desk, none covering another: displays in one
    /// row, equally large and slightly turned in, a Mac mini or laptop in front.
    /// ponytail: three at most, the picked one among them; the drawer has every Mac.
    static func places(for macs: [ControlDesk.Mac], picked: String?) -> [Place] {
        guard macs.count > 1 else { return macs.map { Place(mac: $0, picture: back(ControlMacShape(name: $0.name))) } }
        var shown = Array(macs.prefix(3))
        if let other = macs.dropFirst(3).first(where: { $0.id == picked }) { shown[2] = other }
        let shapes = shown.map { ControlMacShape(name: $0.name) }
        let spots = ControlDeskSpot.spots(large: shapes.map { $0 != .mini && $0 != .laptop })
        return zip(spots, zip(shown, shapes)).sorted { $0.0 < $1.0 }.map { spot, mac in
            Place(mac: mac.0, picture: together["\(assetName(mac.1))\(spot.assetName)"] ?? back(mac.1))
        }
    }

    /// Macs ordered left-to-right as drawn on the desk, followed by any off-desk Macs,
    /// so horizontal swipes always move in the visual direction of the gesture.
    static func swipeOrder(for macs: [ControlDesk.Mac], places: [Place]) -> [ControlDesk.Mac] {
        let onDesk = places.sorted { $0.picture.touch.midX < $1.picture.touch.midX }.map(\.mac)
        let onDeskIDs = Set(onDesk.map(\.id))
        return onDesk + macs.filter { !onDeskIDs.contains($0.id) }
    }

    /// Clamps the floating Connect/Open/Retry pill inside safe horizontal and vertical bounds
    /// so outer 3-display Macs, long localizations, and Split View never clip off-screen or collide with the drawer.
    static func clampedButtonPosition(
        _ point: CGPoint,
        buttonWidth: CGFloat,
        pageSize: CGSize,
        safe: EdgeInsets,
        closedTop: CGFloat
    ) -> CGPoint {
        let halfW = buttonWidth / 2
        let minX = safe.leading + halfW + 12
        let maxX = max(minX, pageSize.width - safe.trailing - halfW - 12)
        let minY = safe.top + 36
        let maxY = max(minY, closedTop - 32)
        return CGPoint(
            x: min(maxX, max(minX, point.x)),
            y: min(maxY, max(minY, point.y))
        )
    }

    /// Progressive rubber-band resistance past a drag boundary (Apple Fluid Interfaces curve).
    static func rubberband(_ overshoot: CGFloat, dimension: CGFloat = 140, constant: CGFloat = 0.55) -> CGFloat {
        guard overshoot != 0, dimension > 0 else { return 0 }
        return (overshoot * dimension * constant) / (dimension + constant * abs(overshoot))
    }

    private static func assetName(_ shape: ControlMacShape) -> String {
        switch shape {
        case .studio: "NightStudio"
        case .display: "NightDisplay"
        case .iMac: "NightiMac"
        case .laptop: "NightLaptop"
        case .mini: "NightMini"
        }
    }

    /// One of several Macs. `x` and `y` are its edges in the scene.
    private static func placed(_ shape: String, _ spot: ControlDeskSpot, screen: [(CGFloat, CGFloat)], x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>,
                               light: CGPoint? = nil) -> (String, Picture) {
        let middle = CGPoint(x: (x.lowerBound + x.upperBound) / 2, y: (y.lowerBound + y.upperBound) / 2)
        let screenY = screen.isEmpty ? middle.y : screen.map(\.1).reduce(0, +) / 4 * size.height
        return ("\(shape)\(spot.assetName)", Picture(
            "\(shape)\(spot.assetName)", screen: screen, portrait: .zero,
            // The camera only leans toward it, so its neighbours stay in view.
            aim: CGPoint(x: 195 + (middle.x - 195) / 20, y: screenY),
            // Above a mini, over a front laptop's keyboard, below three displays, on every other screen.
            button: screen.isEmpty ? CGPoint(x: middle.x, y: y.lowerBound - 36)
                : [.rowLeft, .rowMiddle, .rowRight].contains(spot) ? CGPoint(x: middle.x, y: 494)
                : spot >= .frontLeft ? CGPoint(x: middle.x, y: y.upperBound - 22) : nil,
            touch: CGRect(x: x.lowerBound, y: y.lowerBound, width: x.upperBound - x.lowerBound, height: y.upperBound - y.lowerBound).insetBy(dx: -6, dy: -6),
            light: light))
    }

    private static let together = Dictionary(uniqueKeysWithValues: [(String, Picture)]([
        placed("NightDisplay", .center, screen: [(0.19441, 0.27609), (0.78416, 0.27803), (0.77795, 0.42775), (0.19981, 0.42512)], x: 71...311, y: 227...413),
        placed("NightDisplay", .left, screen: [(0.07056, 0.35565), (0.45764, 0.34678), (0.46048, 0.44448), (0.0786, 0.45509)], x: 24...183, y: 289...416),
        placed("NightDisplay", .right, screen: [(0.55357, 0.34716), (0.93745, 0.35909), (0.92844, 0.45918), (0.54981, 0.4449)], x: 211...370, y: 289...418),
        placed("NightDisplay", .rowLeft, screen: [(0.03077, 0.42869), (0.31031, 0.41911), (0.31427, 0.4896), (0.03751, 0.50035)], x: 9...125, y: 351...445),
        placed("NightDisplay", .rowMiddle, screen: [(0.36215, 0.41804), (0.64276, 0.4193), (0.64112, 0.48985), (0.36316, 0.48843)], x: 139...253, y: 350...438),
        placed("NightDisplay", .rowRight, screen: [(0.69159, 0.42083), (0.96831, 0.43299), (0.96094, 0.50514), (0.68704, 0.4915)], x: 266...381, y: 352...448),
        placed("NightLaptop", .center, screen: [(0.28847, 0.31577), (0.70702, 0.31728), (0.70434, 0.44325), (0.28524, 0.44128)], x: 98...279, y: 262...424),
        placed("NightLaptop", .frontLeft, screen: [(0.08067, 0.518), (0.35049, 0.50884), (0.36253, 0.58997), (0.09274, 0.60032)], x: 30...158, y: 427...544),
        placed("NightLaptop", .frontMiddle, screen: [(0.3519, 0.50937), (0.6319, 0.51424), (0.62547, 0.59929), (0.3453, 0.59376)], x: 121...248, y: 427...545),
        placed("NightLaptop", .frontRight, screen: [(0.61975, 0.51083), (0.88879, 0.52127), (0.87497, 0.60396), (0.60605, 0.59215)], x: 217...349, y: 428...547),
        placed("NightMini", .center, screen: [(0.19441, 0.27609), (0.78416, 0.27803), (0.77795, 0.42775), (0.19981, 0.42512)], x: 71...311, y: 227...431, light: CGPoint(x: 206.2, y: 424.4)),
        placed("NightMini", .frontLeft, screen: [], x: 62...131, y: 481...527, light: CGPoint(x: 124.6, y: 515.1)),
        placed("NightMini", .frontMiddle, screen: [], x: 155...220, y: 469...512, light: CGPoint(x: 211.6, y: 502.9)),
        placed("NightMini", .frontRight, screen: [], x: 242...307, y: 483...528, light: CGPoint(x: 291.6, y: 520.6)),
        placed("NightStudio", .center, screen: [(0.19441, 0.27609), (0.78416, 0.27803), (0.77795, 0.42775), (0.19981, 0.42512)], x: 71...311, y: 227...439, light: CGPoint(x: 218.6, y: 426.2)),
        placed("NightStudio", .left, screen: [(0.07056, 0.35565), (0.45764, 0.34678), (0.46048, 0.44448), (0.0786, 0.45509)], x: 24...183, y: 289...434, light: CGPoint(x: 122.1, y: 422.6)),
        placed("NightStudio", .right, screen: [(0.55357, 0.34716), (0.93745, 0.35909), (0.92844, 0.45918), (0.54981, 0.4449)], x: 211...370, y: 289...435, light: CGPoint(x: 307.7, y: 428.0)),
        placed("NightStudio", .rowLeft, screen: [(0.03077, 0.42869), (0.31031, 0.41911), (0.31427, 0.4896), (0.03751, 0.50035)], x: 9...125, y: 351...457, light: CGPoint(x: 93.9, y: 448.5)),
        placed("NightStudio", .rowMiddle, screen: [(0.36215, 0.41804), (0.64276, 0.4193), (0.64112, 0.48985), (0.36316, 0.48843)], x: 139...253, y: 350...451, light: CGPoint(x: 209.1, y: 445.2)),
        placed("NightStudio", .rowRight, screen: [(0.69159, 0.42083), (0.96831, 0.43299), (0.96094, 0.50514), (0.68704, 0.4915)], x: 266...381, y: 352...459, light: CGPoint(x: 322.0, y: 454.2)),
        placed("NightiMac", .center, screen: [(0.19595, 0.2756), (0.78267, 0.27752), (0.77653, 0.42641), (0.20129, 0.4238)], x: 71...311, y: 227...413),
        placed("NightiMac", .left, screen: [(0.07145, 0.35529), (0.45658, 0.34647), (0.45942, 0.44362), (0.07944, 0.45417)], x: 24...183, y: 289...416),
        placed("NightiMac", .right, screen: [(0.55466, 0.34685), (0.9366, 0.35871), (0.92765, 0.45824), (0.55091, 0.44405)], x: 211...370, y: 289...418),
        placed("NightiMac", .rowLeft, screen: [(0.03139, 0.42842), (0.30953, 0.41889), (0.31347, 0.48898), (0.03809, 0.49967)], x: 9...125, y: 351...444),
        placed("NightiMac", .rowMiddle, screen: [(0.36287, 0.4178), (0.64207, 0.41905), (0.64044, 0.4892), (0.36387, 0.4878)], x: 139...253, y: 350...438),
        placed("NightiMac", .rowRight, screen: [(0.69239, 0.42061), (0.96772, 0.43271), (0.9604, 0.50445), (0.68786, 0.49089)], x: 266...381, y: 352...447)
    ]))
}

extension ProjectionTransform {
    /// Lays a flat view of `size` onto four corners: top left, top right, bottom right, bottom left.
    init(_ size: CGSize, onto p: [CGPoint]) {
        guard p.count == 4, size.width > 0, size.height > 0 else {
            self.init()
            return
        }
        let dx1 = p[1].x - p[2].x, dx2 = p[3].x - p[2].x, sx = p[0].x - p[1].x + p[2].x - p[3].x
        let dy1 = p[1].y - p[2].y, dy2 = p[3].y - p[2].y, sy = p[0].y - p[1].y + p[2].y - p[3].y
        let den = dx1 * dy2 - dx2 * dy1
        guard abs(den) > 1e-6 else {
            self.init()
            return
        }
        let g = (sx * dy2 - dx2 * sy) / den, h = (dx1 * sy - sx * dy1) / den
        self.init()
        m11 = (p[1].x - p[0].x + g * p[1].x) / size.width
        m12 = (p[1].y - p[0].y + g * p[1].y) / size.width
        m13 = g / size.width
        m21 = (p[3].x - p[0].x + h * p[3].x) / size.height
        m22 = (p[3].y - p[0].y + h * p[3].y) / size.height
        m23 = h / size.height
        m31 = p[0].x; m32 = p[0].y; m33 = 1
    }
}

/// One Mac with its own screen on it: live, its last picture, a wallpaper when there is none yet, or off.
struct ControlNightMac: View {
    let mac: ControlDesk.Mac
    let picture: ControlNightScene.Picture
    /// Points per scene point.
    let k: CGFloat
    /// Set only where the live picture is drawn, so it is drawn once.
    var renderer: VideoRendererViewModel?

    var body: some View {
        let strip = ControlNightScene.strip
        Image(picture.name).resizable()
            .frame(width: strip.width * k, height: strip.height * k)
            .overlay(alignment: .topLeading) {
                if picture.screen.count == 4 {
                    let corners = picture.screen.map { CGPoint(x: ($0.x - strip.minX) * k, y: ($0.y - strip.minY) * k) }
                    let flat = CGSize(width: corners[1].x - corners[0].x, height: corners[3].y - corners[0].y)
                    screen
                        .frame(width: flat.width, height: flat.height)
                        .clipped()
                        .projectionEffect(ProjectionTransform(flat, onto: corners))
                }
                if let light = picture.light, mac.status == .offline, !mac.isLive {
                    let size = (picture.name == "NightMiniSolo" ? 8 : 4) * k
                    Circle().fill(Color(hex: 0x14161B)).frame(width: size, height: size)
                        .offset(x: (light.x - strip.minX) * k - size / 2, y: (light.y - strip.minY) * k - size / 2)
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var screen: some View {
        if mac.isLive, let renderer {
            VideoFrameRendererView(pixelBuffer: nil, renderer: renderer)
        } else if mac.status == .offline, !mac.isLive {
            Color.black.opacity(0.94)
        } else if let thumbnail = mac.thumbnail {
            Image(uiImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
        }
    }
}

private struct NightGlassModifier: ViewModifier {
    let radius: CGFloat
    let shade: Double
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let isHighContrast = contrast == .increased
        let effectiveShade = isHighContrast ? max(shade, 0.56) : shade
        if reduceTransparency {
            content
                .background(Color(white: isHighContrast ? 0.10 : 0.12), in: shape)
                .overlay { shape.strokeBorder(.white.opacity(isHighContrast ? 0.55 : 0.28), lineWidth: isHighContrast ? 1.2 : 0.8).allowsHitTesting(false) }
        } else {
            #if os(iOS) && compiler(>=6.2)
            if #available(iOS 26, *) {
                content
                    .background(.black.opacity(effectiveShade), in: shape)
                    .glassEffect(.clear.interactive(interactive), in: shape)
                    .overlay {
                        if isHighContrast {
                            shape.strokeBorder(.white.opacity(0.52), lineWidth: 1.2).allowsHitTesting(false)
                        }
                    }
            } else {
                legacyGlass(content: content, shape: shape, shade: effectiveShade, isHighContrast: isHighContrast)
            }
            #else
            legacyGlass(content: content, shape: shape, shade: effectiveShade, isHighContrast: isHighContrast)
            #endif
        }
    }

    private func legacyGlass(content: Content, shape: RoundedRectangle, shade: Double, isHighContrast: Bool) -> some View {
        content
            .background(.black.opacity(shade), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay {
                shape.strokeBorder(.white.opacity(isHighContrast ? 0.52 : 0.22), lineWidth: isHighContrast ? 1.2 : 0.6)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    /// Apple's clear Liquid Glass, or the system's thinnest material before iOS 26.
    /// `shade` darkens it so white text reads over a white window.
    func nightGlass(_ radius: CGFloat, shade: Double = 0, interactive: Bool = false) -> some View {
        modifier(NightGlassModifier(radius: radius, shade: shade, interactive: interactive))
    }
}

// MARK: - Home

/// Home in the Night theme: your Macs together on a moonlit desk, the picked one lit,
/// over a drawer of clear glass. Closed, the drawer holds the Mac's apps. Pulled up, it adds a preview
/// at the chosen quality and a picture of every Mac. The one button rides from the Mac's screen to the preview.
struct ControlNightDesk: View {
    let macs: [ControlDesk.Mac]
    let selected: ControlDesk.Mac
    let line: LocalizedStringKey
    let isConnecting: Bool
    let isVisible: Bool
    let isRefreshing: Bool
    /// Name of another Mac that currently owns the active live session, when the user is inspecting a different Mac.
    let otherLiveMacName: String?
    @ObservedObject var environment: ClientAppEnvironment
    let renderer: VideoRendererViewModel
    let onSelect: (ControlDesk.Mac) -> Void
    /// The first key's Mac takes the second one's place in the row.
    let onMove: (String, String) -> Void
    let onAdd: () -> Void
    let onRefresh: () -> Void
    let onOpenGuide: () -> Void
    let onEditScreenSharing: (() -> Void)?
    let onHeaderHeightChange: (CGFloat) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var isOpen = false
    /// The row of Macs is being arranged: they move and can be removed.
    @State private var isArranging = false
    /// The drawer's top edge while a finger holds it.
    @State private var heldTop: CGFloat?
    /// Live top edge captured when a drag starts so mid-flight grabs stay continuous.
    @State private var dragOriginTop: CGFloat?
    /// Nil until a drag has shown which way it goes; false means it is not the drawer's.
    @State private var dragIsDrawers: Bool?
    @State private var buttonWidth: CGFloat = 116
    @State private var headerHeight: CGFloat = 0
    @State private var didTriggerPullRefresh = false

    private static let grip: CGFloat = 30
    private static let appsHeight: CGFloat = 92
    /// Slider + labels + Mac row + spacing for Sync; compact (no quality slider) for Screen Sharing / Companion.
    private static let belowPreviewSync: CGFloat = 258
    private static let belowPreviewOther: CGFloat = 176

    /// Every distance the drawer needs, from the page's size and safe areas.
    private struct Metrics {
        let page: CGSize, closedTop: CGFloat, openTop: CGFloat, previewHeight: CGFloat, drawerRadius: CGFloat
        init(page: CGSize, safe: EdgeInsets, headerClearance: CGFloat, belowPreview: CGFloat) {
            self.page = page
            let floor = page.height - safe.bottom
            closedTop = floor - grip - appsHeight
            // Stay below the logo + live measured status block; a short phone gets a shorter preview.
            let room = floor - (safe.top + headerClearance) - grip - appsHeight - belowPreview
            previewHeight = min(200, max(110, room))
            openTop = floor - grip - appsHeight - belowPreview - previewHeight
            // Square-cornered / classic tab bar screens get a modest card radius instead of 40 pt display-corner rounding.
            drawerRadius = safe.bottom < 60 ? 24 : 40
        }
    }

    var body: some View {
        let isRTL = layoutDirection == .rightToLeft
        let belowPreview = selected.usesSync ? Self.belowPreviewSync : Self.belowPreviewOther
        let fallbackHeader: CGFloat = (macs.count > 1 || otherLiveMacName != nil) ? 50 : 30
        let headerClearance = max(headerHeight, fallbackHeader) + 8

        GeometryReader { proxy in
            let safe = proxy.safeAreaInsets
            let metrics = Metrics(
                page: CGSize(width: proxy.size.width + safe.leading + safe.trailing,
                             height: proxy.size.height + safe.top + safe.bottom),
                safe: safe,
                headerClearance: headerClearance,
                belowPreview: belowPreview
            )
            let top = heldTop ?? (isOpen ? metrics.openTop : metrics.closedTop)
            let span = max(metrics.closedTop - metrics.openTop, 1)
            let open = min(1, max(0, (metrics.closedTop - top) / span))
            let places = ControlNightScene.places(for: macs, picked: selected.id)
            let camera = Camera(page: metrics.page, aim: places.first { $0.id == selected.id }?.picture.aim, open: open, isWide: places.count > 1)
            let drawerWidth = metrics.page.width - 12

            ZStack(alignment: .topLeading) {
                desk(places, camera: camera, showsLive: !(selected.isLive && open > 0.5))
                    .overlay { Color.black.opacity(isConnecting ? 0.55 : 0.42 * open).allowsHitTesting(false) }
                    // Ahead of the Macs' own buttons, which still get their taps.
                    .highPriorityGesture(deskGesture(places: places, isRTL: isRTL))
                if !isConnecting {
                    drawer(metrics, drawerWidth: drawerWidth, open: open)
                        .frame(width: drawerWidth, height: max(metrics.page.height - 6 - top, 0), alignment: .top)
                        .clipShape(RoundedRectangle(cornerRadius: metrics.drawerRadius, style: .continuous))
                        // Open, it lies over the Mac's bright screen.
                        .nightGlass(metrics.drawerRadius, shade: 0.12 + 0.38 * open)
                        .offset(x: 6, y: top)
                        .simultaneousGesture(pull(metrics, currentTop: top), including: isArranging ? .subviews : .all)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    if let place = places.first(where: { $0.id == selected.id }) {
                        let start = ControlNightScene.clampedButtonPosition(
                            camera.point(place.picture.button),
                            buttonWidth: buttonWidth,
                            pageSize: metrics.page,
                            safe: safe,
                            closedTop: metrics.closedTop
                        )
                        let endX = isRTL
                            ? (6 + 16 + 14 + buttonWidth / 2)
                            : (metrics.page.width - 6 - 16 - 14 - buttonWidth / 2)
                        let end = CGPoint(x: endX, y: top + Self.grip + Self.appsHeight + metrics.previewHeight - 38)
                        let ease = open * open * (3 - 2 * open)
                        button
                            .position(x: start.x + (end.x - start.x) * ease, y: start.y + (end.y - start.y) * ease)
                            .accessibilitySortPriority(1)
                    }
                }
            }
            .frame(width: metrics.page.width, height: metrics.page.height, alignment: .topLeading)
            .clipped()
            .ignoresSafeArea()
        }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 2) {
                // Several displays look alike, so say which one is picked.
                if macs.count > 1 { Text(verbatim: selected.name).fontWeight(.semibold).lineLimit(1) }
                Text(isRefreshing ? LocalizedStringKey("Looking nearby…") : line).lineLimit(2)
                if let otherLiveMacName {
                    HStack(spacing: 6) {
                        ControlPulseDot(color: ControlDesign.available, isLive: true, size: 6)
                        Text("Live on \(otherLiveMacName)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ControlDesign.ink.opacity(0.85))
                            .lineLimit(1)
                    }
                    .padding(.top, 2)
                }
            }
            .font(.callout).foregroundStyle(ControlDesign.ink)
            .minimumScaleFactor(0.85)
            .id(selected.id)
            .transition(.opacity)
            .padding(.horizontal, ControlDesign.gutter).padding(.top, 2)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                headerHeight = newHeight
                onHeaderHeightChange(newHeight)
            }
        }
        .controlAnimation(.spring(duration: 0.32, bounce: 0), value: selected.id)
        .controlAnimation(.smooth, value: isConnecting)
        .sensoryFeedback(.selection, trigger: isOpen)
        .sensoryFeedback(.impact, trigger: isArranging) { _, new in new }
        .onDisappear { isArranging = false }
        .onChange(of: isArranging) {
            // Lifting a Mac takes the finger away from the drawer's pull without ending it.
            dragIsDrawers = nil
            dragOriginTop = nil
            heldTop = nil
        }
    }

    // MARK: The desk

    /// The whole scene seen a little closer, looking toward the picked Mac without showing past its edges.
    private struct Camera {
        let k: CGFloat, zoom: CGFloat, offset: CGSize
        init(page: CGSize, aim: CGPoint?, open: CGFloat, isWide: Bool) {
            let scene = ControlNightScene.size
            k = max(page.width / scene.width, page.height / scene.height)
            // Several Macs reach almost to the edges, so there is no room to step closer.
            zoom = isWide ? 1 : 1.03 * (1 + 0.05 * (1 - open))
            var aim = aim ?? CGPoint(x: 195, y: 320)
            // An upright page shows them all, so it holds still; a wide one moves up or down to the picked Mac.
            if isWide, page.height > page.width { aim.y = 316 }
            let s = k * zoom
            let y = page.height * (0.3815 - 0.1777 * open)
            offset = CGSize(width: min(0, max(page.width - scene.width * s, page.width / 2 - aim.x * s)),
                            height: min(0, max(page.height - scene.height * s, y - aim.y * s)))
        }
        func point(_ p: CGPoint) -> CGPoint { CGPoint(x: offset.width + p.x * k * zoom, y: offset.height + p.y * k * zoom) }
    }

    private func desk(_ places: [ControlNightScene.Place], camera: Camera, showsLive: Bool) -> some View {
        let k = camera.k, scene = ControlNightScene.size
        return ZStack(alignment: .topLeading) {
            ControlNightRoom(sways: isVisible && !isConnecting).accessibilityHidden(true)
            ForEach(places) { place in
                let isPicked = place.id == selected.id
                ControlNightMac(
                    mac: place.mac,
                    picture: place.picture,
                    k: k,
                    renderer: place.mac.isLive && showsLive ? renderer : nil
                )
                .colorMultiply(Color(white: isPicked ? 1 : 0.72))
                .offset(y: ControlNightScene.strip.minY * k)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            ForEach(places) { place in
                let isPicked = place.id == selected.id
                let touch = place.picture.touch
                Button {
                    AppHaptics.selection()
                    if isPicked { place.mac.open() } else { onSelect(place.mac) }
                } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { place.mac.menu }
                .frame(width: touch.width * k, height: touch.height * k)
                .offset(x: touch.minX * k, y: touch.minY * k)
                .accessibilityLabel(Text("\(place.mac.name), \(Text(place.mac.source))"))
                .accessibilityValue(place.mac.isLive ? Text("live") : Text(place.mac.status.title))
                .accessibilityHint(isPicked ? "Opens this Mac" : "Selects this Mac")
                .accessibilityAddTraits(isPicked ? .isSelected : [])
                .accessibilityHidden(isOpen)
            }
        }
        .frame(width: scene.width * k, height: scene.height * k, alignment: .topLeading)
        .scaleEffect(camera.zoom, anchor: .topLeading)
        .offset(camera.offset)
    }

    /// Sideways swipe steps along visual desk order; pulling down while closed refreshes nearby Macs.
    private func deskGesture(places: [ControlNightScene.Place], isRTL: Bool) -> some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { drag in
                guard !isOpen, !isRefreshing, !didTriggerPullRefresh else { return }
                let dx = drag.translation.width, dy = drag.translation.height
                if dy > 60 && dy > abs(dx) * 1.5 {
                    didTriggerPullRefresh = true
                    AppHaptics.selection()
                    onRefresh()
                }
            }
            .onEnded { drag in
                let pulled = didTriggerPullRefresh
                didTriggerPullRefresh = false
                guard !pulled else { return }
                let x = drag.translation.width
                guard abs(x) > abs(drag.translation.height) * 1.5 else { return }
                let ordered = ControlNightScene.swipeOrder(for: macs, places: places)
                guard let index = ordered.firstIndex(where: { $0.id == selected.id }) else { return }
                let step = (x < 0 ? 1 : -1) * (isRTL ? -1 : 1)
                let next = index + step
                if ordered.indices.contains(next) {
                    AppHaptics.selection()
                    onSelect(ordered[next])
                }
            }
    }

    /// Connect, Open or Retry, on glass over the picked Mac's screen.
    private var button: some View {
        Button {
            AppHaptics.selection()
            selected.open()
        } label: {
            Text(selected.isLive ? "Open" : selected.status == .offline ? "Retry" : "Connect")
                .font(.headline).foregroundStyle(.white)
                .padding(.horizontal, ControlDesign.section)
                .frame(height: 48)
                .contentShape(Capsule())
        }
        .buttonStyle(ControlPressStyle())
        .nightGlass(24, shade: 0.55, interactive: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { buttonWidth = $0 }
        .contextMenu { selected.menu }
        .accessibilityLabel(Text("\(selected.name), \(Text(selected.source)), \(Text(selected.route))"))
        .accessibilityValue(selected.isLive ? Text("live") : Text(selected.status.title))
        .accessibilityHint("Opens this Mac")
        .accessibilityIdentifier("control.night.open")
    }

    // MARK: The drawer

    private func pull(_ metrics: Metrics, currentTop: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { drag in
                if dragIsDrawers == nil {
                    // Require clearer vertical dominance so horizontal scrubbing on the Quality slider
                    // or scrolling the Mac row never accidentally pulls the drawer shut.
                    dragIsDrawers = abs(drag.translation.height) > abs(drag.translation.width) * 1.4
                    if dragIsDrawers == true { dragOriginTop = currentTop }
                }
                guard dragIsDrawers == true else { return }
                let from = dragOriginTop ?? (isOpen ? metrics.openTop : metrics.closedTop)
                let raw = from + drag.translation.height
                if raw < metrics.openTop {
                    heldTop = metrics.openTop + ControlNightScene.rubberband(raw - metrics.openTop)
                } else if raw > metrics.closedTop {
                    heldTop = metrics.closedTop + ControlNightScene.rubberband(raw - metrics.closedTop)
                } else {
                    heldTop = raw
                }
            }
            .onEnded { drag in
                let isDrawers = dragIsDrawers == true
                let from = dragOriginTop ?? (isOpen ? metrics.openTop : metrics.closedTop)
                dragOriginTop = nil
                // The apps ignore the tap that ends a pull.
                Task { dragIsDrawers = nil }
                guard isDrawers else { return }
                let shouldOpen = from + drag.predictedEndTranslation.height < (metrics.openTop + metrics.closedTop) / 2
                let target = shouldOpen ? metrics.openTop : metrics.closedTop
                let remaining = target - (heldTop ?? from)
                let velocity = drag.velocity.height
                let normalizedVelocity: CGFloat = abs(remaining) > 1 ? min(max(velocity / remaining, -8), 8) : 0
                setOpen(shouldOpen, initialVelocity: normalizedVelocity)
            }
    }

    private func setOpen(_ open: Bool, initialVelocity: CGFloat = 0) {
        let anim: Animation = reduceMotion
            ? .easeOut(duration: 0.2)
            : .interpolatingSpring(duration: 0.36, bounce: 0.14, initialVelocity: initialVelocity)
        withAnimation(anim) {
            isOpen = open
            isArranging = false
            heldTop = nil
        }
    }

    private func drawer(_ metrics: Metrics, drawerWidth: CGFloat, open: CGFloat) -> some View {
        VStack(spacing: 0) {
            Button { if dragIsDrawers != true { setOpen(!isOpen) } } label: {
                ZStack {
                    Capsule().fill(.white.opacity(0.48)).frame(width: 36, height: 5)
                    if !isOpen && macs.count > 3 {
                        HStack {
                            Spacer()
                            Text("\(macs.count) Macs")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ControlDesign.ink.opacity(0.65))
                                .padding(.trailing, ControlDesign.inset)
                        }
                    }
                }
                .padding(.top, 7)
                .frame(maxWidth: .infinity, minHeight: Self.grip, alignment: .top)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen
                                ? Text("Close details")
                                : Text("Open details, \(macs.count) Macs and quality"))
            .accessibilityIdentifier("control.night.drawer")

            Group {
                if let openApp = selected.openApp {
                    ControlNightApps(
                        apps: selected.apps,
                        availableWidth: drawerWidth,
                        isEnabled: selected.status != .offline
                    ) { app in
                        if dragIsDrawers != true { openApp(app) }
                    }
                } else {
                    ControlNightNonSyncDock(
                        isScreenSharing: selected.source == "screen sharing",
                        onEdit: onEditScreenSharing,
                        onOpenGuide: onOpenGuide
                    )
                }
            }
            .frame(height: Self.appsHeight, alignment: .top)

            VStack(spacing: 0) {
                ControlNightPreview(
                    mac: selected,
                    environment: environment,
                    renderer: selected.isLive && open > 0.5 ? renderer : nil,
                    isMoving: isOpen && isVisible,
                    buttonWidth: buttonWidth
                )
                .frame(height: metrics.previewHeight)
                .padding(.horizontal, ControlDesign.inset)

                if selected.usesSync {
                    ControlNightQuality(preset: $environment.preferredQualityPreset)
                        .opacity(isArranging ? 0 : 1)
                        .allowsHitTesting(!isArranging)
                        .accessibilityHidden(isArranging)
                        // In the slider's place, so nothing below it moves.
                        .overlay { if isArranging { arrangeBar } }
                        .padding(.horizontal, ControlDesign.gutter)
                        .padding(.top, ControlDesign.stack)
                } else if isArranging {
                    arrangeBar
                        .padding(.horizontal, ControlDesign.gutter)
                        .padding(.top, ControlDesign.stack)
                }

                ControlNightMacRow(
                    macs: macs,
                    selectedKey: selected.key,
                    isShown: isOpen,
                    isArranging: $isArranging,
                    onSelect: onSelect,
                    onMove: onMove,
                    onAdd: {
                        isArranging = false
                        onAdd()
                    }
                )
                .padding(.top, selected.usesSync ? 12 : 18)
            }
            .opacity(min(1, open * 2.4))
            .allowsHitTesting(open > 0.5)
            .accessibilityHidden(open < 0.5)
        }
    }

    private var arrangeBar: some View {
        HStack {
            Text("Drag to reorder").font(.subheadline).foregroundStyle(ControlDesign.ink.opacity(0.85))
            Spacer()
            Button { withAnimation(.smooth(duration: 0.25)) { isArranging = false } } label: {
                Text("Done").font(.subheadline.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                    .padding(.horizontal, 18).frame(height: 36).contentShape(Capsule())
            }
            .buttonStyle(ControlPressStyle())
            .nightGlass(18, interactive: true)
            .accessibilityIdentifier("control.night.arrangeDone")
        }
        .transition(.opacity)
    }
}

/// First-run / empty-library Home in the Night theme: the same moonlit room, ready for your first Mac.
struct ControlNightEmptyDesk: View {
    let isVisible: Bool
    let isSearching: Bool
    let onAdd: (ControlMacSource?) -> Void
    let onRefresh: () -> Void
    let onOpenGuide: (ControlGuideTopic) -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { proxy in
                let safe = proxy.safeAreaInsets
                let page = CGSize(
                    width: proxy.size.width + safe.leading + safe.trailing,
                    height: proxy.size.height + safe.top + safe.bottom
                )
                let k = max(page.width / ControlNightScene.size.width, page.height / ControlNightScene.size.height)
                ControlNightRoom(sways: isVisible)
                    .frame(width: ControlNightScene.size.width * k, height: ControlNightScene.size.height * k)
                    .frame(width: page.width, height: page.height, alignment: .top)
                    .clipped()
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: ControlDesign.inset) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your desk is ready")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                    Text("Connect straight to built-in macOS Screen Sharing, or open Vamp Sync on your Mac to see it here.")
                        .font(.subheadline)
                        .foregroundStyle(ControlDesign.ink.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)
                }

                ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                    ControlPrimaryButton(title: "Add your Mac", symbol: "plus", fillsWidth: false) {
                        onAdd(nil)
                    }
                    .accessibilityIdentifier("control.firstMac")

                    Button(action: onRefresh) {
                        ControlCapsule(title: isSearching ? "Looking…" : "Look nearby", height: ControlDesign.minTouchTarget)
                    }
                    .buttonStyle(ControlPressStyle())
                    .disabled(isSearching)

                    Button {
                        AppHaptics.selection()
                        onOpenGuide(.setup)
                    } label: {
                        ControlCapsule(title: "Setup guide", symbol: "book", height: ControlDesign.minTouchTarget)
                    }
                    .buttonStyle(ControlPressStyle())
                }
            }
            .padding(ControlDesign.gutter)
            .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
            .nightGlass(28, shade: 0.36)
            .padding(.horizontal, ControlDesign.gutter)
            .padding(.bottom, ControlDesign.section)
        }
        .overlay(alignment: .topLeading) {
            Text(isSearching ? "Looking nearby…" : "No Macs yet")
                .font(.callout)
                .foregroundStyle(ControlDesign.ink)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, 2)
        }
    }
}

/// Actionable dock shown for built-in Screen Sharing / Companion Macs instead of a dead text notice.
private struct ControlNightNonSyncDock: View {
    let isScreenSharing: Bool
    let onEdit: (() -> Void)?
    let onOpenGuide: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: ControlDesign.gap) {
                if isScreenSharing, let onEdit {
                    Button {
                        AppHaptics.selection()
                        onEdit()
                    } label: {
                        Label("Edit", systemImage: "slider.horizontal.3")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ControlDesign.ink)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .nightGlass(18, shade: 0.25, interactive: true)
                    }
                    .buttonStyle(ControlPressStyle())
                }
                Button {
                    AppHaptics.selection()
                    onOpenGuide()
                } label: {
                    Label("Guide", systemImage: "book")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .nightGlass(18, shade: 0.25, interactive: true)
                }
                .buttonStyle(ControlPressStyle())
                Link(destination: VampProductLinks.syncDownload) {
                    Label("Get Vamp Sync", systemImage: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .nightGlass(18, shade: 0.25, interactive: true)
                }
                .buttonStyle(ControlPressStyle())
            }
            Text("Add Vamp Sync on your Mac for apps, audio & 60 fps.")
                .font(.caption)
                .foregroundStyle(ControlDesign.ink.opacity(0.8))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, ControlDesign.inset)
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity)
    }
}

/// The Mac's apps. A tap connects and goes straight to that app's window.
private struct ControlNightApps: View {
    let apps: [ControlAppShelf.App]
    let availableWidth: CGFloat
    let isEnabled: Bool
    let onOpen: (ControlAppShelf.App?) -> Void

    private var maxApps: Int { availableWidth < 385 ? 4 : 5 }
    private var iconBox: CGFloat { availableWidth < 385 ? 52 : (availableWidth < 410 ? 54 : 58) }
    private var fallbackTile: CGFloat { availableWidth < 385 ? 44 : 48 }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(apps.prefix(maxApps)) { app in
                item(app.name) { icon(app) } action: { onOpen(app) }
            }
            item(String(localized: "All apps")) {
                Image(systemName: "square.grid.2x2.fill").font(.system(size: 20)).foregroundStyle(ControlDesign.ink)
                    .frame(width: fallbackTile, height: fallbackTile)
                    .background(.white.opacity(0.14), in: .rect(cornerRadius: 12, style: .continuous))
            } action: { onOpen(nil) }
        }
        .padding(.horizontal, 10)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.38)
    }

    private func item(_ name: String, @ViewBuilder icon: () -> some View, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                icon().frame(width: iconBox, height: iconBox)
                Text(verbatim: name)
                    .font(.caption)
                    .foregroundStyle(ControlDesign.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 3)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityIdentifier("control.night.app")
    }

    @ViewBuilder private func icon(_ app: ControlAppShelf.App) -> some View {
        if let icon = app.icon, let image = UIImage(data: icon) {
            // A Mac's icons carry their own margin.
            Image(uiImage: image).resizable().interpolation(.high)
        } else {
            Image(systemName: app.symbol).font(.system(size: 22, weight: .medium)).foregroundStyle(.white)
                .frame(width: fallbackTile, height: fallbackTile)
                .background(.white.opacity(0.14), in: .rect(cornerRadius: 12, style: .continuous))
        }
    }
}

/// What the next session will look like: the Mac's picture, as sharp and as smooth as the chosen quality.
private struct ControlNightPreview: View {
    let mac: ControlDesk.Mac
    @ObservedObject var environment: ClientAppEnvironment
    /// Set while the live picture is drawn here instead of on the desk.
    let renderer: VideoRendererViewModel?
    let isMoving: Bool
    let buttonWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var isOff: Bool { mac.status == .offline && !mac.isLive }
    private var preset: StreamQualityPreset { environment.effectivePreferredQualityPreset }

    var body: some View {
        GeometryReader { proxy in
            if mac.isLive, let renderer {
                // Live stream fits cleanly inside the preview card without synthetic zoom or sine drift.
                VideoFrameRendererView(pixelBuffer: nil, renderer: renderer)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            } else {
                let isSlow = mac.usesSync && preset == .performance
                TimelineView(.animation(minimumInterval: isSlow ? 1 / 30 : 1 / 60, paused: !isMoving || reduceMotion || isOff || scenePhase != .active)) { context in
                    let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
                    ZStack(alignment: .topLeading) {
                        picture
                            .frame(width: proxy.size.width * 1.4, height: proxy.size.width * 0.875)
                            .blur(radius: mac.usesSync ? softness : 0)
                            .offset(x: proxy.size.width * -0.2 + 16 * sin(t * 0.16), y: proxy.size.width * -0.13 + 7 * sin(t * 0.23))
                        if !isOff, !(mac.usesSync && environment.prefersViewOnly) {
                            ControlNightPointer()
                                .offset(x: proxy.size.width * 0.52 + 80 * sin(t * 0.7) + 22 * sin(t * 1.7),
                                        y: proxy.size.height * 0.4 + 30 * sin(t * 1.05 + 1))
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
        }
        .background(Color(hex: 0x14161C))
        .overlay(alignment: .bottom) {
            Rectangle().fill(.ultraThinMaterial)
                .overlay { Color.black.opacity(0.62) }
                .mask { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5)) }
                .frame(height: 84)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 1) {
                Text(facts.0).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
                Text(facts.1).font(.footnote).lineLimit(2).minimumScaleFactor(0.85)
            }
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .padding(.leading, ControlDesign.inset)
            .padding(.trailing, buttonWidth + 28)
            .padding(.bottom, 14)
            .accessibilityElement(children: .combine)
        }
        .overlay(alignment: .topLeading) {
            if mac.usesSync {
                Button { environment.prefersViewOnly.toggle() } label: {
                    Label(environment.prefersViewOnly ? "View only" : "Full control",
                          systemImage: environment.prefersViewOnly ? "eye" : "cursorarrow")
                        .font(.footnote.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, ControlDesign.stack).frame(height: 32)
                        .nightGlass(16, shade: 0.55, interactive: true)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle())
                .sensoryFeedback(.selection, trigger: environment.prefersViewOnly)
                .accessibilityValue(environment.prefersViewOnly ? Text("View only") : Text("Full control"))
                .accessibilityHint("Switches between full control and view-only mode")
                .accessibilityIdentifier("control.night.viewOnly")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .controlAnimation(.smooth, value: preset)
    }

    @ViewBuilder private var picture: some View {
        Group {
            if let thumbnail = mac.thumbnail { Image(uiImage: thumbnail).resizable() } else { Image("NightWallpaper").resizable() }
        }
        .aspectRatio(contentMode: .fill)
        .colorMultiply(Color(white: isOff ? 0.36 : 1)).saturation(isOff ? 0.6 : 1)
    }

    /// Eco really sends half the width and height; the rest differ in how much detail the bitrate keeps.
    private var softness: CGFloat {
        switch preset {
        case .performance: 1.6
        case .balanced: 0.7
        case .quality: 0.2
        case .ultra: 0
        }
    }

    private var facts: (LocalizedStringKey, LocalizedStringKey) {
        if isOff { return ("Offline", "Open Vamp Sync or wake this Mac") }
        guard mac.usesSync else { return ("Screen Sharing", "Built into macOS") }
        if environment.lowPowerModeEnabled {
            return ("Low power · 30 fps", "Capped to save battery")
        }
        switch preset {
        case .performance: return ("Half size at 30 fps", "Up to 8 Mbps")
        case .balanced: return ("60 fps", "Up to 24 Mbps")
        case .quality: return ("60 fps", "Up to 36 Mbps")
        case .ultra: return ("Every pixel at 60 fps", "Up to 48 Mbps")
        }
    }
}

private struct ControlNightPointer: View {
    var body: some View {
        let arrow = Path { path in
            path.addLines([CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 19.5), CGPoint(x: 5.6, y: 15.2), CGPoint(x: 8.5, y: 22),
                           CGPoint(x: 11.5, y: 20.7), CGPoint(x: 8.6, y: 14.1), CGPoint(x: 14.9, y: 14.1)])
            path.closeSubpath()
        }
        arrow.fill(.black).overlay { arrow.stroke(.white, lineWidth: 1.3) }.frame(width: 17, height: 25).accessibilityHidden(true)
    }
}

/// Eco to Full on the system's own slider, with names that can be tapped.
private struct ControlNightQuality: View {
    @Binding var preset: StreamQualityPreset
    private static let presets: [(StreamQualityPreset, LocalizedStringKey)] =
        [(.performance, "Eco"), (.balanced, "Balanced"), (.quality, "Sharp"), (.ultra, "Full")]
    private var index: Int { Self.presets.firstIndex { $0.0 == preset } ?? 1 }

    var body: some View {
        VStack(spacing: -6) {
            Slider(value: Binding { Double(index) } set: { preset = Self.presets[Int($0.rounded())].0 }, in: 0...3, step: 1)
                .tint(ControlDesign.ink)
                // The first and last names stand under the ends of the track.
                .padding(.horizontal, 26)
                .accessibilityLabel("Quality")
                .accessibilityValue(Text(Self.presets[index].1))
            HStack(spacing: 0) {
                ForEach(Self.presets, id: \.0) { value, name in
                    Button { preset = value } label: {
                        Text(name).font(.subheadline.weight(value == preset ? .bold : .medium))
                            .foregroundStyle(value == preset ? ControlDesign.ink : ControlDesign.ink.opacity(0.82))
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: preset)
    }
}

/// A picture of every Mac, in the order you gave them. The row stays where you left it: picking a Mac or
/// one going offline moves nothing. Hold a Mac to arrange them: drag to reorder, minus to remove.
private struct ControlNightMacRow: View {
    let macs: [ControlDesk.Mac]
    let selectedKey: String
    /// While the drawer is closed the row may bring the picked Mac into view; nobody sees it move.
    let isShown: Bool
    @Binding var isArranging: Bool
    let onSelect: (ControlDesk.Mac) -> Void
    let onMove: (String, String) -> Void
    let onAdd: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lifted: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollViewReader { reader in
                ScrollView(.horizontal) { row }
                    .scrollIndicators(.hidden)
                    .onChange(of: selectedKey, initial: true) { _, key in if !isShown { reader.scrollTo(key) } }
            }
        }
        .onChange(of: isArranging) { _, arranging in
            if !arranging { lifted = nil }
        }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(macs, id: \.key) { mac in
                let isMini = ControlMacShape(name: mac.name) == .mini
                tile(mac)
                    .phaseAnimator(isArranging && !reduceMotion ? [-1.1, 1.1] : [0]) { tile, angle in
                        tile.rotationEffect(.degrees(angle))
                    } animation: { _ in .easeInOut(duration: 0.14) }
                    .overlay(alignment: .topLeading) {
                        if isArranging, let remove = mac.remove {
                            removeButton(mac, remove)
                                .offset(y: isMini ? 28 : 0)
                        }
                    }
                    // Holding a Mac lifts it, like an app on the Home Screen, and starts arranging.
                    .onDrag {
                        lifted = mac.key
                        withAnimation(.smooth(duration: 0.25)) { isArranging = true }
                        return NSItemProvider(object: mac.name as NSString)
                    } preview: { portrait(mac) }
                    .onDrop(of: [.text], delegate: ControlMacDrop(key: mac.key, lifted: $lifted, onMove: onMove))
            }
            addTile
        }
        .padding(.horizontal, 4)
    }

    private func tile(_ mac: ControlDesk.Mac) -> some View {
        let isPicked = mac.key == selectedKey
        return Button { if !isArranging { onSelect(mac) } } label: {
            VStack(spacing: 1) {
                portrait(mac).colorMultiply(Color(white: isPicked || isArranging ? 1 : 0.55))
                Text(verbatim: mac.name).font(.subheadline.weight(isPicked ? .bold : .medium)).foregroundStyle(ControlDesign.ink)
                Text(note(mac))
                    .font(.footnote).foregroundStyle(ControlDesign.ink.opacity(0.82))
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(width: 122)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .contextMenu { mac.menu }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
        .accessibilityIdentifier("control.night.mac")
        .accessibilityActions { arrangeActions(mac) }
    }

    /// Dragging, for VoiceOver.
    @ViewBuilder private func arrangeActions(_ mac: ControlDesk.Mac) -> some View {
        if let index = macs.firstIndex(where: { $0.key == mac.key }) {
            if index > 0 { Button("Move left") { onMove(mac.key, macs[index - 1].key) } }
            if index < macs.count - 1 { Button("Move right") { onMove(mac.key, macs[index + 1].key) } }
        }
        if let remove = mac.remove { Button("Remove", action: remove) }
    }

    private func removeButton(_ mac: ControlDesk.Mac, _ remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            Image(systemName: "minus").font(.footnote.weight(.bold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .nightGlass(13, shade: 0.45, interactive: true)
                .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .transition(.scale.combined(with: .opacity))
        .accessibilityLabel("Remove \(mac.name)")
        .accessibilityIdentifier("control.night.remove")
    }

    private var addTile: some View {
        Button(action: onAdd) {
            VStack(spacing: 1) {
                Image(systemName: "plus").font(.title3.weight(.medium)).foregroundStyle(ControlDesign.ink)
                    .frame(width: 52, height: 52)
                    .nightGlass(26, interactive: true)
                    .frame(width: 118, height: 108)
                Text("Add a Mac").font(.subheadline.weight(.medium)).foregroundStyle(ControlDesign.ink)
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(width: 122)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("control.night.add")
    }

    private func note(_ mac: ControlDesk.Mac) -> LocalizedStringKey {
        if mac.isLive { return "Live" }
        switch mac.status {
        case .online: return mac.usesSync ? "Ready" : mac.source == "companion" ? "Companion" : "Screen Sharing"
        case .offline: return "Offline"
        case .checking: return "Checking…"
        case .unverified: return "Not verified"
        }
    }

    private func portrait(_ mac: ControlDesk.Mac) -> some View {
        ControlNightPortrait(mac: mac, size: CGSize(width: 118, height: 108))
    }
}

/// One Mac on its own, out of the scene.
struct ControlNightPortrait: View {
    let mac: ControlDesk.Mac
    let size: CGSize

    var body: some View {
        let picture = ControlNightScene.small(ControlMacShape(name: mac.name)), strip = ControlNightScene.strip
        let k = min(size.width / picture.portrait.width, size.height / picture.portrait.height)
        ControlNightMac(mac: mac, picture: picture, k: k)
            .brightness(0.04)
            .offset(x: -(picture.portrait.midX - strip.midX) * k, y: -(picture.portrait.midY - strip.midY) * k)
            .frame(width: size.width, height: size.height)
            .clipped()
            // The shadow on the desk runs toward physical right in the rendered art; keep the fade pinned right even in RTL.
            .mask { LinearGradient(stops: [.init(color: .black, location: 0.86), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing) }
            .environment(\.layoutDirection, .leftToRight)
    }
}

/// Macs make room as the lifted one passes over them.
private struct ControlMacDrop: DropDelegate {
    let key: String
    @Binding var lifted: String?
    let onMove: (String, String) -> Void

    func validateDrop(info: DropInfo) -> Bool { lifted != nil }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func dropEntered(info: DropInfo) {
        guard let lifted, lifted != key else { return }
        withAnimation(.snappy(duration: 0.3)) { onMove(lifted, key) }
    }
    func performDrop(info: DropInfo) -> Bool {
        lifted = nil
        return true
    }
}

// MARK: - Apps to offer before connecting

/// Each Mac's most useful apps, remembered from its last app list so Home can offer them before connecting.
/// Names and icons only, never window titles. Kept in this device's caches and dropped with the Mac.
@MainActor
final class ControlAppShelf: ObservableObject {
    struct App: Codable, Identifiable, Equatable {
        let id: String
        let name: String
        var icon: Data?

        /// Until the Mac has sent its own icons.
        var symbol: String {
            switch id {
            case "com.apple.Safari": "safari.fill"
            case "com.apple.Terminal": "apple.terminal.fill"
            case "com.apple.mail": "envelope.fill"
            case "com.apple.Notes": "note.text"
            case "com.apple.finder": "folder.fill"
            default: "app.fill"
            }
        }
    }

    static let shared = ControlAppShelf()
    /// Every Mac has these.
    static let builtIn = [App(id: "com.apple.finder", name: "Finder"), App(id: "com.apple.Safari", name: "Safari"),
                          App(id: "com.apple.Terminal", name: "Terminal"), App(id: "com.apple.mail", name: "Mail"),
                          App(id: "com.apple.Notes", name: "Notes")]

    @Published private(set) var apps: [UUID: [App]] = [:]
    private let file = URL.cachesDirectory.appending(path: "control-app-shelf.json")

    private init() {
        if let data = try? Data(contentsOf: file) { apps = (try? JSONDecoder().decode([UUID: [App]].self, from: data)) ?? [:] }
    }

    /// Recently opened apps first, then what is running on the Mac.
    func record(_ list: [RemoteApplication], recentIDs: [String], for hostID: UUID) {
        guard !list.isEmpty else { return }
        // A page of the list may leave out what an earlier one had.
        let rank = { (app: RemoteApplication) in app.isActive ? 0 : app.isRunning ? 1 : 2 }
        let fresh = list.sorted { rank($0) < rank($1) }.compactMap { app in
            app.iconPNGBase64.flatMap { Data(base64Encoded: $0) }.map { App(id: app.id, name: app.name, icon: $0) }
        }
        let known = fresh + (apps[hostID] ?? []).filter { old in !fresh.contains { $0.id == old.id } }
        let recent = recentIDs.compactMap { id in known.first { $0.id == id } }
        let shelf = Array((recent + known.filter { !recentIDs.contains($0.id) }).prefix(5))
        guard !shelf.isEmpty, apps[hostID] != shelf else { return }
        apps[hostID] = shelf
        save()
    }

    func prune(keeping ids: Set<UUID>) {
        guard apps.keys.contains(where: { !ids.contains($0) }) else { return }
        apps = apps.filter { ids.contains($0.key) }
        save()
    }

    private func save() {
        try? JSONEncoder().encode(apps).write(to: file, options: [.atomic, .completeFileProtection])
    }
}

import SwiftUI

extension EnvironmentValues {
    /// True while the Paper theme is on. Paper is a light appearance, so `colorScheme` is `.light` too.
    @Entry var isPaper = false
}

/// Tells a window's views which drawn theme is on: Night, Paper, or neither,
/// and enforces its color scheme so Night never pairs light-mode dark ink with a black room.
struct ControlTheme: ViewModifier {
    @AppStorage(ControlAppearance.storageKey) private var appearance = ControlAppearance.default
    func body(content: Content) -> some View {
        content
            .environment(\.isPaper, appearance.active == .paper)
            .environment(\.isNight, appearance.active == .night)
            .preferredColorScheme(appearance.colorScheme)
    }
}

/// The Paper theme's page: white squared paper. One square is 5 cm on the desk.
struct ControlPaper: View {
    static let square: CGFloat = 18
    static let sheet = Color(hex: 0xFAFAF8)
    static let ink = Color(hex: 0x111111)
    /// Rules between lines of a list.
    static let rule = ink.opacity(0.26)

    var body: some View {
        Self.sheet
            .overlay {
                GeometryReader { geometry in
                    // Counted from the screen's corner, so squares meet where one sheet covers another.
                    let corner = geometry.frame(in: .global).origin
                    Canvas { context, size in
                        var grid = Path()
                        for x in stride(from: -corner.x.truncatingRemainder(dividingBy: Self.square), through: size.width, by: Self.square) {
                            grid.addRect(CGRect(x: x, y: 0, width: 1, height: size.height))
                        }
                        for y in stride(from: -corner.y.truncatingRemainder(dividingBy: Self.square), through: size.height, by: Self.square) {
                            grid.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                        }
                        context.fill(grid, with: .color(Color(hex: 0x111827).opacity(0.06)))
                    }
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// What a session is drawn on: black, or paper in the Paper theme.
struct ControlSessionGround: View {
    @Environment(\.isPaper) private var isPaper
    var body: some View {
        if isPaper { ControlPaper() } else { Color.black.ignoresSafeArea() }
    }
}

/// Around the Mac's picture on paper, where a white window would otherwise run into the page.
struct ControlPictureOutline: View {
    let rect: CGRect
    @Environment(\.isPaper) private var isPaper
    var body: some View {
        if isPaper {
            Rectangle().strokeBorder(ControlPaper.ink, lineWidth: 1.2)
                .frame(width: rect.width + 2.4, height: rect.height + 2.4)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Macs drawn to scale

/// Which Mac to draw. Macs don't tell this app their model, so the name decides.
enum ControlMacShape {
    case studio, display, iMac, laptop, mini

    init(name: String) {
        let name = name.lowercased()
        self = if name.contains("book") { .laptop }
            else if name.contains("imac") { .iMac }
            else if name.contains("mini") { .mini }
            else if name.contains("studio") { .studio }
            else { .display }
    }

    /// Centimetres on the desk, stand included.
    var size: CGSize {
        switch self {
        case .studio, .display: CGSize(width: 62.3, height: 47.8)
        case .iMac: CGSize(width: 54.7, height: 46.1)
        case .laptop: CGSize(width: 32.2, height: 22.6)
        case .mini: CGSize(width: 32.2, height: 28.9)
        }
    }
}

/// One Mac in outline, standing on the bottom edge of its frame.
struct ControlMacOutline<Picture: View>: View {
    enum Screen { case picture, blank, hatched, placeholder }
    let shape: ControlMacShape
    /// Points per centimetre.
    let k: CGFloat
    let screen: Screen
    @ViewBuilder let picture: Picture

    private var ink: Color { ControlPaper.ink }
    private var soft: Color { Color(hex: 0x8A8B90) }
    private var stroke: StrokeStyle {
        StrokeStyle(lineWidth: 1.2, dash: screen == .placeholder ? [3, 3] : [])
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            switch shape {
            case .studio, .display:
                stand(neck: 11.2, foot: 20, height: 11.6)
                display(width: 62.3, height: 36.2, radius: 1.7, bezel: 1.1).padding(.bottom, 11.6 * k)
                if shape == .studio {
                    box(width: 19.7, height: 9.5, hasPorts: true).frame(maxWidth: .infinity, alignment: .leading)
                }
            case .iMac:
                stand(neck: 10.6, foot: 16, height: 10.5)
                VStack(spacing: -1.2) {
                    display(width: 54.7, height: 31.3, radius: 1.7, bezel: 1)
                    outline(UnevenRoundedRectangle(bottomLeadingRadius: 1.7 * k, bottomTrailingRadius: 1.7 * k))
                        .frame(width: 54.7 * k, height: 4.3 * k)
                }
                .padding(.bottom, 10.5 * k)
            case .laptop:
                display(width: 30, height: 20.8, radius: 1.3, bezel: 0.8).padding(.bottom, 1.8 * k)
                outline(UnevenRoundedRectangle(bottomLeadingRadius: 1.4 * k, bottomTrailingRadius: 1.4 * k))
                    .overlay(alignment: .top) { Capsule().fill(soft).frame(width: 5.6 * k, height: 2) }
                    .frame(width: 32.2 * k, height: 1.8 * k)
            case .mini:
                // A Mac mini brings no display, so its screen hangs above it, dashed.
                display(width: 32.2, height: 18.3, radius: 1.1, bezel: 0.8, dashed: true).padding(.bottom, 10.6 * k)
                Rectangle().fill(soft).frame(width: 1, height: 5.6 * k).padding(.bottom, 5 * k)
                box(width: 12.7, height: 5, hasPorts: false)
            }
        }
        .frame(width: shape.size.width * k, height: shape.size.height * k, alignment: .bottom)
        .accessibilityHidden(true)
    }

    private func outline(_ shape: some InsettableShape) -> some View {
        shape.fill(screen == .placeholder ? .clear : .white).overlay { shape.strokeBorder(ink, style: stroke) }
    }

    private func stand(neck: CGFloat, foot: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            Rectangle().fill(screen == .placeholder ? .clear : .white)
                .overlay { Rectangle().strokeBorder(soft, style: StrokeStyle(lineWidth: 1, dash: stroke.dash)) }
                .frame(width: neck * k, height: height * k)
            if screen != .placeholder { Capsule().fill(ink).frame(width: foot * k, height: 0.8 * k) }
        }
    }

    private func box(width: CGFloat, height: CGFloat, hasPorts: Bool) -> some View {
        outline(UnevenRoundedRectangle(topLeadingRadius: 1.6 * k, bottomLeadingRadius: 0.8 * k,
                                       bottomTrailingRadius: 0.8 * k, topTrailingRadius: 1.6 * k))
            .overlay(alignment: .bottom) {
                HStack(spacing: 1.1 * k) {
                    if hasPorts {
                        ForEach(0..<2, id: \.self) { _ in Capsule().fill(soft).frame(width: 1.4 * k, height: 0.55 * k) }
                    }
                    Spacer(minLength: 0)
                    Circle().fill(ink).frame(width: 0.8 * k, height: 0.8 * k)
                }
                .padding(.horizontal, 2.2 * k)
                .padding(.bottom, height * 0.25 * k)
                .opacity(screen == .placeholder ? 0 : 1)
            }
            .frame(width: width * k, height: height * k)
    }

    @ViewBuilder
    private func display(width: CGFloat, height: CGFloat, radius: CGFloat, bezel: CGFloat, dashed: Bool = false) -> some View {
        let edge = RoundedRectangle(cornerRadius: radius * k, style: .continuous)
        ZStack {
            switch screen {
            case .picture:
                edge.fill(dashed ? .white : Color(hex: 0x0A0A0B))
                Color.black.overlay { picture }
                    .clipShape(RoundedRectangle(cornerRadius: max(1, (radius - bezel * 0.7) * k), style: .continuous))
                    .padding(bezel * k)
            case .hatched:
                edge.fill(.white)
                ControlHatch().clipShape(edge)
            case .blank:
                edge.fill(.white)
                ControlSymbol().fill(ink.opacity(0.14)).frame(width: height * 0.3 * k, height: height * 0.3 * k)
            case .placeholder:
                Color.clear
            }
        }
        .overlay { edge.strokeBorder(ink, style: StrokeStyle(lineWidth: 1.2, dash: dashed ? [3, 3] : stroke.dash)) }
        .frame(width: width * k, height: height * k)
    }
}

/// Diagonal hatching: a screen that is off.
private struct ControlHatch: View {
    var body: some View {
        Canvas { context, size in
            var lines = Path()
            for x in stride(from: -size.height, through: size.width, by: 8.5) {
                lines.move(to: CGPoint(x: x, y: size.height))
                lines.addLine(to: CGPoint(x: x + size.height, y: 0))
            }
            context.stroke(lines, with: .color(Color(hex: 0xC9CACE)), lineWidth: 1)
        }
    }
}

// MARK: - The desk

private extension VerticalAlignment {
    private enum Desk: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.bottom] }
    }
    /// The desk line: Macs stand on it, their names hang below it.
    static let desk = VerticalAlignment(Desk.self)
}

/// Home in the Paper theme: every Mac at its real size on a desk line, with its last or live picture.
/// A tap picks a Mac; tapping the picked one opens it, like its button does.
struct ControlDesk: View {
    struct Mac: Identifiable {
        let id: String
        let name: String
        let source: LocalizedStringKey
        let route: LocalizedStringKey
        let status: ControlMacStatus
        var thumbnail: UIImage?
        var isLive = false
        /// Set for the Macs a two-page Home can show on its right page.
        var stageID: UUID?
        let open: () -> Void
        /// Vamp Sync Macs only: their apps, and connecting straight to one (nil: to the whole list).
        var apps: [ControlAppShelf.App] = []
        var openApp: ((ControlAppShelf.App?) -> Void)?
        var menu = AnyView(EmptyView())
        /// What the order of Macs is remembered by; see `ControlMacOrder`.
        var key = ""
        /// Asks, then takes the Mac off Home. Nil while it is live.
        var remove: (() -> Void)?
        var usesSync: Bool { openApp != nil }
    }

    let macs: [Mac]
    let selectedID: String?
    let renderer: VideoRendererViewModel
    let onSelect: (Mac) -> Void
    /// In Duo book pose the right page already hosts the live `VideoFrameRendererView`;
    /// setting this false avoids mounting a duplicate live Metal renderer on the desk.
    var showsLivePicture: Bool = true
    @State private var width: CGFloat = 362

    private static let margin: CGFloat = 14
    private static let gap: CGFloat = 12
    private static let pointsPerCentimetre = ControlPaper.square / 5
    private var room: CGFloat { max(width - Self.margin * 2, 200) }

    /// One Mac fills the desk. More share one scale, which fits a big display beside a laptop.
    private var scale: CGFloat {
        if macs.count == 1, let only = macs.first {
            return min(room / (ControlMacShape(name: only.name).size.width * Self.pointsPerCentimetre), 2)
        }
        let pair = (ControlMacShape.display.size.width + ControlMacShape.laptop.size.width) * Self.pointsPerCentimetre
        return min(1, max(0.75, (room - Self.gap) / pair))
    }

    private func drawnWidth(_ mac: Mac) -> CGFloat {
        ControlMacShape(name: mac.name).size.width * Self.pointsPerCentimetre * scale
    }

    /// Each Mac goes on the first shelf with room for it.
    private var shelves: [[Mac]] {
        var shelves: [(used: CGFloat, macs: [Mac])] = []
        for mac in macs {
            let needed = drawnWidth(mac)
            if let index = shelves.firstIndex(where: { $0.used + Self.gap + needed <= room }) {
                shelves[index].used += Self.gap + needed
                shelves[index].macs.append(mac)
            } else {
                shelves.append((needed, [mac]))
            }
        }
        return shelves.map(\.macs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            ForEach(shelves, id: \.first?.id) { shelf($0) }
            Text("1 square = \((5 / Double(scale)).formatted(.number.precision(.fractionLength(0...1)))) cm")
                .font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
                .padding(.leading, Self.margin + 4)
                .accessibilityHidden(true)
        }
        // `minWidth: 0` reports the room on offer, not the shelves' width, which could never shrink again.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private func shelf(_ macs: [Mac]) -> some View {
        ZStack(alignment: Alignment(horizontal: .leading, vertical: .desk)) {
            HStack(alignment: .desk, spacing: Self.gap) {
                ForEach(Array(macs.enumerated()), id: \.element.id) { index, mac in
                    if index > 0 { Spacer(minLength: 0) }
                    place(mac)
                }
            }
            .padding(.horizontal, Self.margin)
            Rectangle().fill(ControlPaper.ink).frame(height: 1)
                .alignmentGuide(.desk) { $0[.top] }
                .allowsHitTesting(false)
        }
    }

    private func place(_ mac: Mac) -> some View {
        let isSelected = mac.id == selectedID
        return Button {
            AppHaptics.selection()
            if isSelected { mac.open() } else { onSelect(mac) }
        } label: {
            VStack(alignment: .leading, spacing: ControlDesign.stack) {
                ControlMacOutline(shape: ControlMacShape(name: mac.name), k: Self.pointsPerCentimetre * scale,
                                  screen: screen(of: mac)) { picture(of: mac) }
                    .overlay(alignment: .bottom) {
                        if isSelected { Capsule().fill(ControlDesign.primary).frame(height: 4).offset(y: 2.5) }
                    }
                    .alignmentGuide(.desk) { $0[.bottom] }
                (mac.status == .online ? Text(verbatim: mac.name) : Text("\(mac.name), \(Text(mac.status.title))"))
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? ControlDesign.ink : ControlDesign.secondary)
                    .lineLimit(2).minimumScaleFactor(0.85)
                    .multilineTextAlignment(.leading)
                    .padding(.leading, 4)
                    .frame(width: drawnWidth(mac), alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .contextMenu { mac.menu }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(mac.name), \(Text(mac.source)), \(Text(mac.route))"))
        .accessibilityValue(mac.isLive ? Text("live") : Text(mac.status.title))
        .accessibilityHint(isSelected ? "Opens this Mac" : "Picks this Mac")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("control.desk.mac")
    }

    private func screen(of mac: Mac) -> ControlMacOutline<AnyView>.Screen {
        if mac.isLive { return (showsLivePicture || mac.thumbnail != nil) ? .picture : .blank }
        if mac.status == .offline { return .hatched }
        return mac.thumbnail == nil ? .blank : .picture
    }

    private func picture(of mac: Mac) -> AnyView {
        if mac.isLive && showsLivePicture {
            return AnyView(VideoFrameRendererView(pixelBuffer: nil, renderer: renderer))
        }
        guard let thumbnail = mac.thumbnail else { return AnyView(EmptyView()) }
        return AnyView(Image(uiImage: thumbnail).resizable().aspectRatio(contentMode: .fill))
    }
}

/// The picked Mac and its one action, floating above the tab bar.
struct ControlDeskBar: View {
    let mac: ControlDesk.Mac
    let onEnd: () -> Void
    var body: some View {
        HStack(spacing: ControlDesign.gap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: mac.name).font(.headline).foregroundStyle(ControlDesign.ink)
                HStack(spacing: 6) {
                    ControlPulseDot(color: mac.isLive ? ControlDesign.available : mac.status.tint, isLive: mac.isLive)
                    Text("\(Text(mac.source)) · \(mac.isLive ? Text("live") : mac.status == .online ? Text(mac.route) : Text(mac.status.title))")
                }
                .font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            Spacer(minLength: ControlDesign.gap)
            if mac.isLive {
                Button(action: onEnd) { ControlCapsule(title: "End", style: .end, height: ControlDesign.minTouchTarget) }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityLabel("End session")
            }
            ControlPrimaryButton(title: mac.isLive ? "Open" : mac.status == .offline ? "Retry" : "Connect",
                                 symbol: mac.isLive ? "arrow.up.right" : "arrow.right", action: mac.open)
                .accessibilityIdentifier("control.desk.open")
                .layoutPriority(1)
        }
        .padding(.leading, ControlDesign.gutter)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .controlGlass(radius: ControlDesign.section, emphasis: .elevated)
    }
}

/// Two Macs that stand for any: dashed where the first Mac will go, hatched while the app is locked.
struct ControlEmptyDesk: View {
    var screen = ControlMacOutline<EmptyView>.Screen.placeholder
    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(alignment: .bottom) {
                ControlMacOutline(shape: .studio, k: 3.4, screen: screen) { EmptyView() }
                Spacer(minLength: ControlDesign.gap)
                ControlMacOutline(shape: .laptop, k: 3.4, screen: screen) { EmptyView() }
            }
            .padding(.horizontal, 14)
            Rectangle().fill(ControlPaper.ink).frame(height: 1)
        }
        .accessibilityHidden(true)
    }
}

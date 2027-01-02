import SwiftUI
import SharedModels

/// Vamp Control's visual identity: ink, native clear glass, and one crimson accent.
enum ControlDesign {
    static let canvas = Color.dynamic(light: 0xF5F5F5, dark: 0x0F1013)
    static let ink = Color.dynamic(light: 0x181818, dark: 0xF3F3F3)
    static let secondary = Color.dynamic(light: 0x686868, dark: 0xAAAAAA)
    static let accent = Color.dynamic(light: 0x181818, dark: 0xF3F3F3)
    /// The suite's one brand accent, shared with Vamp Sync and Control for Mac: only the
    /// single primary action on a screen (Connect, Open, Unlock). White text passes 4.5:1 on both.
    static let primary = Color.dynamic(light: 0xC42A50, dark: 0xD12E57)
    static let primaryInk = Color.white
    /// Ending something: a soft crimson capsule, never the solid primary.
    static let endInk = Color.dynamic(light: 0xA3223F, dark: 0xFFA3B8)
    static let endFill = Color.dynamic(light: 0xC42A50, dark: 0xD12E57, lightAlpha: 0.10, darkAlpha: 0.18)
    /// Status is the one place color appears; everything else stays monochrome.
    static let available = Color.dynamic(light: 0x1F9D55, dark: 0x3DD07A)
    static let caution = Color.dynamic(light: 0xB86E00, dark: 0xF2A93B)
    /// The shell prompt: `$`, `+`. Terminal green, the one color outside status.
    static let prompt = available
    static let buttonInk = Color.dynamic(light: 0xFFFFFF, dark: 0x181818)
    static let line = Color.dynamic(light: 0x181818, dark: 0xF3F3F3, lightAlpha: 0.12, darkAlpha: 0.12)
    static let plate = Color.dynamic(light: 0xFFFFFF, dark: 0x242424)
    /// Session chrome. Sessions are dark whatever the app's appearance: white on black.
    /// Only the Paper theme puts them in light mode, where the same chrome is ink on white.
    static let chrome = Color.dynamic(light: 0x111111, dark: 0xFFFFFF)
    /// Small buttons on that chrome: a light wash, or plain white on paper.
    static let chromeFill = Color.dynamic(light: 0xFFFFFF, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let chromeInverse = Color.dynamic(light: 0xFFFFFF, dark: 0x000000)
    /// Behind chrome that floats over the Mac's picture. Paper needs it nearly solid.
    static func chromeGround(_ opacity: Double) -> Color {
        .dynamic(light: 0xFFFFFF, dark: 0x000000, lightAlpha: max(opacity, 0.94), darkAlpha: opacity)
    }
    // One 4-pt grid for every Control screen; nothing below picks its own number.
    /// Related things: a label and its card, sibling cards, a dot and its text.
    static let gap: CGFloat = 8
    /// An icon and its text; lines stacked inside a card.
    static let stack: CGFloat = 12
    /// Card edge to text. Labels outside cards start here too, so all text shares one column.
    static let inset: CGFloat = 16
    /// Screen edge to card.
    static let gutter: CGFloat = 20
    /// Between sections.
    static let section: CGFloat = 24
    /// Every card, and the controls nested inside one.
    static let radius: CGFloat = 20
    static let innerRadius: CGFloat = 12
    /// Key/value lines and single-line rows; two-line tappable rows.
    static let lineHeight: CGFloat = 48
    static let rowHeight: CGFloat = 64
    static let buttonHeight: CGFloat = 40
    static let smallButtonHeight: CGFloat = 32
    /// Glass icon tiles and round icon buttons.
    static let tile: CGFloat = 40
    /// Minimum HIG tap target size for interactive chrome.
    static let minTouchTarget: CGFloat = 44
    /// Single-column readable measure for forms, settings, and guidance on tablets/foldables.
    static let readableWidth: CGFloat = 600
    static let maxWidth: CGFloat = 720
    /// Two-pane home from here up: the unfolded iPhone Duo panel is 951 pt wide.
    static let wideMinWidth: CGFloat = 700
    static let wideMaxWidth: CGFloat = 1080

    static func companionMessage(_ message: String) -> String {
        message.replacingOccurrences(of: "Vamp Assistant", with: "Vamp Companion")
            .replacingOccurrences(of: "Vamp Stream", with: "Vamp Control")
            .replacingOccurrences(of: "port 9575", with: "the port shown on your Mac")
    }
}

/// Switches for features that are not ready to be on by default.
enum ControlExperiments {
    /// Vamp Companion pairing, kept for a future app. Saved Companion Macs keep working either way.
    static let companionKey = "control.experimental.companion"
}

enum ControlAppearance: String, CaseIterable, Identifiable {
    case system, light, dark, night, paper
    /// The app's primary default appearance for new installs and unset preferences.
    static let `default`: Self = .night
    /// The themes on offer. Paper is hidden for now: add it here, and to the row in Settings, to bring it back.
    static let offered: [Self] = [.night, .system, .light, .dark]
    /// The theme to draw. A saved theme that is hidden looks Light until it returns, and stays saved.
    var active: Self { Self.offered.contains(self) ? self : .light }
    static let storageKey = "control.appearance"
    /// Resolved preference from UserDefaults, falling back to `.default` when unset.
    static func current(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init) ?? .default
    }
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .system: "Automatic"
        case .light: "Light"
        case .dark: "Dark"
        case .night: "Night"
        case .paper: "Paper"
        }
    }
    var colorScheme: ColorScheme? {
        switch active {
        case .system: nil
        case .light, .paper: .light
        case .dark, .night: .dark
        }
    }
}

/// Connected windows: one identity across the toolbar, splash, and app icon.
struct ControlSymbol: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 64
        return Path(ControlMarkGeometry.silhouette())
            .applying(CGAffineTransform(scaleX: scale, y: scale))
            .applying(CGAffineTransform(translationX: rect.midX - 32 * scale,
                                       y: rect.midY - 32 * scale))
    }
}

struct ControlWordmark: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            ControlSymbol().fill(ControlDesign.accent)
                .frame(width: 18, height: 18)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
            Text("vamp").font(.system(size: 19, weight: .bold)).tracking(-0.7)
            Text("CONTROL").font(.system(size: 10, weight: .semibold, design: .monospaced)).tracking(1.6)
                .foregroundStyle(ControlDesign.secondary)
        }
        .foregroundStyle(ControlDesign.ink)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Vamp Control")
    }
}

/// The brand mark on a clear glass tile, the way the app icon reads.
struct ControlGlassLogo: View {
    var size: CGFloat = ControlDesign.tile
    var body: some View {
        ControlSymbol().fill(ControlDesign.accent)
            .frame(width: size * 0.44, height: size * 0.44)
            .frame(width: size, height: size)
            .controlGlass(radius: size * 0.3, interactive: false, emphasis: .control)
            .accessibilityHidden(true)
    }
}

/// Small monospaced caps: section labels, source tags, and status meta.
/// Scales gently with Dynamic Type so labels remain legible across Accessibility sizes without breaking chrome.
struct ControlMono: View {
    let text: LocalizedStringKey
    var size: CGFloat = 10
    var color = ControlDesign.secondary
    @ScaledMetric(relativeTo: .caption2) private var scaleFactor: CGFloat = 10

    private var scaledSize: CGFloat {
        let ratio = min(max(scaleFactor / 10, 1.0), 1.45)
        return (size * ratio).rounded()
    }

    var body: some View {
        Text(text).font(.system(size: scaledSize, weight: .semibold, design: .monospaced))
            .textCase(.uppercase).tracking(1.1).foregroundStyle(color)
    }
}

/// Ambient canvas behind clear glass: two colorless light blooms that drift slowly and a faint grid.
/// Proportions scale to the container so 320 pt Slide Over, phones, and 13" iPads all look balanced.
struct ControlBackground: View {
    @Environment(\.isPaper) private var isPaper
    @Environment(\.isNight) private var isNight
    var body: some View {
        if isPaper { ControlPaper() } else if isNight { ControlNightBackground() } else { ControlBloomBackground() }
    }
}

private struct ControlBloomBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var drift = false
    var body: some View {
        let topOpacity = scheme == .dark ? 0.14 : 0.08
        let bottomOpacity = scheme == .dark ? 0.10 : 0.055
        GeometryReader { proxy in
            let shortest = max(min(proxy.size.width, proxy.size.height), 320)
            let topDiameter = min(max(shortest * 1.45, 480), 920)
            let bottomDiameter = min(max(shortest * 1.35, 440), 860)
            ZStack {
                ControlDesign.canvas
                let driftAnimation: Animation? = (!reduceMotion && scenePhase == .active && drift)
                    ? .easeInOut(duration: 14).repeatForever(autoreverses: true)
                    : nil
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                ControlDesign.ink.opacity(topOpacity),
                                ControlDesign.ink.opacity(topOpacity * 0.35),
                                .clear
                            ],
                            center: .center,
                            startRadius: 24,
                            endRadius: topDiameter * 0.5
                        )
                    )
                    .frame(width: topDiameter, height: topDiameter)
                    .offset(
                        x: proxy.size.width * (drift ? -0.22 : -0.36),
                        y: proxy.size.height * (drift ? -0.26 : -0.34)
                    )
                    .animation(driftAnimation, value: drift)
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                ControlDesign.ink.opacity(bottomOpacity),
                                ControlDesign.ink.opacity(bottomOpacity * 0.35),
                                .clear
                            ],
                            center: .center,
                            startRadius: 20,
                            endRadius: bottomDiameter * 0.5
                        )
                    )
                    .frame(width: bottomDiameter, height: bottomDiameter)
                    .offset(
                        x: proxy.size.width * (drift ? 0.28 : 0.42),
                        y: proxy.size.height * (drift ? 0.36 : 0.28)
                    )
                    .animation(driftAnimation, value: drift)
                Canvas { context, size in
                    var path = Path()
                    for x in stride(from: 0, through: size.width, by: 40) {
                        path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for y in stride(from: 0, through: size.height, by: 40) {
                        path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(path, with: .color(ControlDesign.ink.opacity(scheme == .dark ? 0.06 : 0.045)), lineWidth: 0.5)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            // Never use global `withAnimation(.repeatForever)` in onAppear: SwiftUI leaks
            // that repeating transaction into sibling layout passes (causing headers/rows
            // in ControlHomeView to float back and forth). Scope the animation to the
            // two background circles via `.animation(driftAnimation, value: drift)`.
            drift = !reduceMotion && scenePhase == .active
        }
        .onChange(of: reduceMotion) { _, reduce in
            drift = !reduce && scenePhase == .active
        }
        .onChange(of: scenePhase) { _, phase in
            drift = phase == .active && !reduceMotion
        }
    }
}

enum ControlGlassEmphasis {
    /// Broad surfaces stay transparent so the backdrop reads through.
    case surface
    /// Compact controls keep a visible optical rim.
    case control
    /// Floating cards over scrolling content stay readable without underlying text bleeding through.
    case elevated
    var opacity: Double {
        switch self {
        case .surface: 0.55
        case .control: 0.8
        case .elevated: 1
        }
    }
}

/// Solid canvas backing with a soft feather at the inner edge so scrolling rows dissolve
/// cleanly without bleeding through docked CTAs.
struct ControlEdgeFade: View {
    let edge: VerticalEdge
    @Environment(\.isPaper) private var isPaper
    @Environment(\.isNight) private var isNight

    var body: some View {
        if isPaper {
            // The squares run on under the docked controls.
            ControlPaper().padding(edge == .bottom ? .top : .bottom, -24).mask { fade(Color.black) }
        } else if isNight {
            // Soft dark veil over the moonlit backdrop instead of a hard opaque canvas seam.
            fade(Color.black.opacity(0.72))
        } else {
            fade(ControlDesign.canvas)
        }
    }

    private func fade(_ ground: Color) -> some View {
        VStack(spacing: 0) {
            if edge == .bottom {
                LinearGradient(
                    colors: [ground.opacity(0), ground],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 24)
                ground
            } else {
                ground
                LinearGradient(
                    colors: [ground, ground.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 24)
            }
        }
        .padding(edge == .bottom ? .top : .bottom, -24)
        .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ControlGlass: ViewModifier {
    var radius: CGFloat
    var interactive: Bool
    var emphasis: ControlGlassEmphasis
    @Environment(\.isPaper) private var isPaper

    func body(content: Content) -> some View {
        if isPaper {
            // Paper has no glass: a white shape with a black outline.
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            content
                .background { shape.fill(.white.opacity(emphasis == .surface ? 0.72 : 1)) }
                .overlay { shape.strokeBorder(ControlPaper.ink, lineWidth: 1).allowsHitTesting(false) }
        } else {
            content.modifier(ControlLiquidGlass(radius: radius, interactive: interactive, emphasis: emphasis))
        }
    }
}

private struct ControlLiquidGlass: ViewModifier {
    var radius: CGFloat
    var interactive: Bool
    var emphasis: ControlGlassEmphasis
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let strokeColor: Color = {
            if contrast == .increased {
                return ControlDesign.ink.opacity(0.45)
            }
            return emphasis == .elevated && scheme == .dark ? Color.white.opacity(0.16) : ControlDesign.line
        }()
        content
            .background {
                // Light mode has little to refract; a faint lift keeps surfaces off the page.
                if scheme == .light && emphasis == .surface {
                    shape.fill(Color.white.opacity(0.3))
                        .shadow(color: .black.opacity(0.07), radius: 18, y: 10)
                }
            }
            .background {
                if emphasis == .elevated {
                    if reduceTransparency {
                        shape.fill(ControlDesign.plate)
                            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.14), radius: 22, y: 10)
                    } else {
                        ZStack {
                            shape.fill(.regularMaterial)
                            shape.fill(ControlDesign.plate.opacity(scheme == .dark ? 0.92 : 0.96))
                        }
                        .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.14), radius: 24, y: 10)
                    }
                } else if reduceTransparency {
                    shape.fill(ControlDesign.plate)
                } else {
                    #if os(iOS) && compiler(>=6.2)
                    if #available(iOS 26, *) {
                        // Geometry-locked so glass never changes the content's measured size.
                        GeometryReader { proxy in
                            Color.clear.frame(width: proxy.size.width, height: proxy.size.height)
                                .glassEffect(interactive ? .clear.interactive() : .clear, in: .rect(cornerRadius: radius))
                                .opacity(emphasis.opacity)
                        }
                        .allowsHitTesting(false)
                    } else {
                        legacyGlassFill(shape: shape)
                    }
                    #else
                    legacyGlassFill(shape: shape)
                    #endif
                }
            }
            .overlay {
                shape.strokeBorder(
                    strokeColor,
                    lineWidth: contrast == .increased ? 1.1 : (emphasis == .elevated ? 0.8 : 0.6)
                )
            }
    }

    @ViewBuilder
    private func legacyGlassFill(shape: RoundedRectangle) -> some View {
        // Distinct surface vs. control separation on iOS 17–18 (pre-Liquid Glass),
        // keeping Light Mode controls crisp off the #F5F5F5 canvas.
        if emphasis == .control {
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(ControlDesign.plate.opacity(scheme == .light ? 0.62 : 0.24))
            }
            .shadow(color: .black.opacity(scheme == .light ? 0.06 : 0.16), radius: 8, y: 3)
        } else {
            ZStack {
                shape.fill(.ultraThinMaterial)
                if scheme == .light {
                    shape.fill(Color.white.opacity(0.42))
                }
            }
        }
    }
}

extension View {
    func controlGlass(radius: CGFloat = ControlDesign.radius, interactive: Bool = false,
                      emphasis: ControlGlassEmphasis = .surface) -> some View {
        modifier(ControlGlass(radius: radius, interactive: interactive, emphasis: emphasis))
    }
}

/// Every button's look: clear, colorless glass. A pale page gives glass little to bend,
/// so a bright rim and a soft shadow show its edge.
private struct ControlButtonGlass: ViewModifier {
    var shade: Double = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isPaper) private var isPaper
    func body(content: Content) -> some View {
        let isLight = scheme == .light
        content
            .controlGlass(radius: 100, interactive: true, emphasis: .control)
            .background {
                if !isPaper {
                    Capsule().fill(shade > 0 ? Color.black.opacity(shade) : .white.opacity(isLight ? 0.5 : 0.07))
                        .shadow(color: .black.opacity(isLight ? 0.16 : 0.3), radius: 7, y: 3)
                }
            }
            .overlay {
                if !isPaper {
                    Capsule().strokeBorder(LinearGradient(colors: [.white.opacity(isLight ? 1 : 0.42), .white.opacity(isLight ? 0.3 : 0.06)],
                                                          startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func controlButtonGlass(shade: Double = 0) -> some View { modifier(ControlButtonGlass(shade: shade)) }
}

struct ControlPrimaryButton: View {
    let title: LocalizedStringKey
    var symbol = "arrow.right"
    var isDisabled = false
    var fillsWidth = false
    let action: () -> Void

    var body: some View {
        // ponytail: a plain capsule; .borderedProminent + .large draws a giant pill on iOS 26.
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title)
                Image(systemName: symbol).font(.footnote.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isDisabled ? ControlDesign.secondary : ControlDesign.ink)
            .padding(.horizontal, ControlDesign.inset)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: max(ControlDesign.buttonHeight, ControlDesign.minTouchTarget))
            .controlButtonGlass()
            .opacity(isDisabled ? 0.6 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(ControlPressStyle())
        .disabled(isDisabled)
    }
}

/// A compact glass capsule label, with crimson lettering for ending or removing something.
/// Rows and cards draw it inside their own buttons, so it carries no action itself.
struct ControlCapsule: View {
    enum Style { case glass, end }
    let title: LocalizedStringKey
    var symbol: String?
    var style: Style = .glass
    var height: CGFloat = ControlDesign.smallButtonHeight
    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            if let symbol { Image(systemName: symbol).font(.caption.weight(.bold)) }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(style == .end ? ControlDesign.endInk : ControlDesign.ink)
        .padding(.horizontal, ControlDesign.stack + 2)
        .frame(minHeight: height)
        .controlButtonGlass()
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle().inset(by: height < ControlDesign.minTouchTarget ? -((ControlDesign.minTouchTarget - height) / 2) : 0))
    }
}

/// "Vamp Control" set in the suite's serif, the way the Mac apps title their windows.
struct ControlSerifWordmark: View {
    var size: CGFloat = 23
    @ScaledMetric(relativeTo: .title2) private var scaleBase: CGFloat = 23

    private var scaledSize: CGFloat {
        let ratio = min(max(scaleBase / 23, 1.0), 1.3)
        return (size * ratio).rounded()
    }

    var body: some View {
        Text(verbatim: "Vamp Control")
            .font(.system(size: scaledSize, weight: .regular, design: .serif))
            .tracking(0.3)
            .foregroundStyle(ControlDesign.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .accessibilityLabel("Vamp Control")
            .accessibilityAddTraits(.isHeader)
    }
}

/// The suite's shared promo card: glass over a soft crimson bloom, a mark tile with a badge,
/// a mono eyebrow, the benefit and its honest catch, and a light capsule that never competes
/// with the screen's primary action. Opens the browser only.
struct ControlPromoCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var title: LocalizedStringKey = "Reach another Mac"
    var detail: LocalizedStringKey = "Put Vamp Sync on it, approve this device once, and it shows up here."
    /// Set once the person confirms Vamp Sync is on their Mac. Every promo card then stays hidden;
    /// Settings > On Your Mac keeps the Get Vamp Sync link.
    @AppStorage("control.promo.syncInstalled") private var syncInstalled = false
    @State private var confirming = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isPaper) private var isPaper

    var body: some View {
        if !syncInstalled {
            Group { if confirming { approval } else { promo } }
                .padding(ControlDesign.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    RadialGradient(colors: [ControlDesign.primary.opacity(isPaper ? 0 : scheme == .dark ? 0.32 : 0.16), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 300)
                        .clipShape(RoundedRectangle(cornerRadius: ControlDesign.radius + 4, style: .continuous))
                }
                .controlGlass(radius: ControlDesign.radius + 4)
                .controlAnimation(.snappy, value: confirming)
        }
    }

    private var promo: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            HStack(alignment: .top, spacing: ControlDesign.stack + 2) {
                ZStack(alignment: .bottomTrailing) {
                    ControlSymbol().fill(Color.white)
                        .frame(width: 22, height: 22)
                        .frame(width: 48, height: 48)
                        .background(LinearGradient(colors: [Color(white: 0.17), Color(white: 0.07)], startPoint: .top, endPoint: .bottom),
                                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.white.opacity(0.16), lineWidth: 0.8) }
                    Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 21, height: 21)
                        .background(ControlDesign.primary, in: Circle())
                        .overlay { Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5) }
                        .offset(x: 6, y: 6)
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    eyebrow("VAMP SYNC · FREE")
                    Text(title).font(.headline)
                    Text(detail)
                        .font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button { confirming = true } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ControlDesign.secondary)
                        .frame(width: 28, height: 28)
                        .controlGlass(radius: 14, emphasis: .control)
                        .contentShape(Rectangle().inset(by: -8))
                }
                .buttonStyle(ControlPressStyle())
                .accessibilityLabel("Dismiss")
                .accessibilityHint("Asks whether Vamp Sync is already on your Mac")
            }
            ControlFlowLayout(spacing: ControlDesign.stack, rowSpacing: ControlDesign.gap) {
                Link(destination: VampProductLinks.syncDownload) { lightCapsule("Get Vamp Sync", symbol: "arrow.up.right") }
                    .buttonStyle(ControlPressStyle())
                Link("Compare editions", destination: VampProductLinks.syncEditions)
                    .font(.footnote).foregroundStyle(ControlDesign.secondary)
                    .frame(minHeight: ControlDesign.smallButtonHeight)
            }
        }
    }

    /// Users who already installed Vamp Sync or prefer built-in Screen Sharing can dismiss cleanly.
    private var approval: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            HStack(alignment: .top, spacing: ControlDesign.stack + 2) {
                Image(systemName: "checkmark")
                    .font(.system(size: 19, weight: .bold)).foregroundStyle(ControlDesign.available)
                    .frame(width: 48, height: 48)
                    .controlGlass(radius: 13, emphasis: .control)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    eyebrow("VAMP SYNC")
                    Text("Hide this Vamp Sync reminder?").font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Built-in macOS Screen Sharing works without it. Get Vamp Sync stays in Settings whenever you want H.264, audio, or Terminal.")
                        .font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ControlFlowLayout(spacing: ControlDesign.stack, rowSpacing: ControlDesign.gap) {
                Button { withAnimation(reduceMotion ? nil : .snappy) { syncInstalled = true } } label: {
                    lightCapsule("Hide card", symbol: "checkmark")
                }
                .buttonStyle(ControlPressStyle())
                .accessibilityIdentifier("control.promo.installed")
                Button("Keep showing") { confirming = false }
                    .font(.footnote.weight(.semibold)).foregroundStyle(ControlDesign.secondary)
                    .frame(minHeight: ControlDesign.minTouchTarget)
            }
        }
    }

    private func eyebrow(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced)).tracking(1.1)
            .foregroundStyle(ControlDesign.endInk)
    }

    private func lightCapsule(_ title: LocalizedStringKey, symbol: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Image(systemName: symbol).font(.caption.weight(.bold)).accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Color(white: 0.07))
        .padding(.horizontal, ControlDesign.stack + 2)
        .frame(minHeight: ControlDesign.smallButtonHeight)
        .background(Color(white: scheme == .dark ? 0.95 : 1), in: Capsule())
        .overlay { Capsule().strokeBorder(isPaper ? ControlPaper.ink : ControlDesign.line, lineWidth: isPaper ? 1 : scheme == .dark ? 0 : 0.6) }
    }
}

/// An open foldable's crease, seen from one view. The iPhone Duo's crease runs across the
/// middle of its inner panel's long side: top to bottom when the panel is held like a book
/// (landscape), side to side when it is held like a laptop (portrait).
struct ControlFold: Equatable {
    /// The crease runs top to bottom, so the screen splits into left and right pages (book pose).
    /// When false, the crease runs left to right: top screen and bottom trackpad/keyboard (laptop pose).
    var isVertical: Bool
    /// Where the crease crosses the view, in the view's own points: x when vertical, y otherwise.
    var crease: CGFloat
    /// Exact hardware division rect (including interactive margins) when reported by iOS 27.1+.
    var divisionFrame: CGRect? = nil
    /// Folded partway (a book, or a laptop), rather than open flat.
    var isHalfOpen: Bool
    /// Clear space the layout leaves on each side of the crease when no hardware rect is present.
    static let gutter: CGFloat = 22

    /// End of the primary half (top in laptop pose, leading in book pose), clear of the fold.
    var primaryEnd: CGFloat {
        if let divisionFrame, divisionFrame.width > 0, divisionFrame.height > 0 {
            return max((isVertical ? divisionFrame.minX : divisionFrame.minY).rounded(.down), 0)
        }
        return max(crease - Self.gutter, 0)
    }

    /// Start of the secondary half (bottom in laptop pose, trailing in book pose), clear of the fold.
    var secondaryStart: CGFloat {
        if let divisionFrame, divisionFrame.width > 0, divisionFrame.height > 0 {
            return (isVertical ? divisionFrame.maxX : divisionFrame.maxY).rounded(.up)
        }
        return crease + Self.gutter
    }

    /// Thickness of the reserved hinge band between the two halves.
    var bandThickness: CGFloat {
        max(secondaryStart - primaryEnd, Self.gutter * 2)
    }

    /// Combines SwiftUI's live `GeometryProxy.reservedRegions(kind: .division)` (which tracks the
    /// hardware fold band and active pose automatically on iOS 27.1+) with `ControlHingeReader`.
    static func resolved(hingeFold: ControlFold?, in proxy: GeometryProxy) -> ControlFold? {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.1, *) {
            if let region = proxy.reservedRegions(kind: .division, options: .includeInactive).first {
                let frame = region.frame
                let hasValidFrame = frame.width > 0 && frame.height > 0
                let isVertical: Bool = hasValidFrame
                    ? (frame.height >= frame.width)
                    : (proxy.size.width >= proxy.size.height)
                let crease = hasValidFrame
                    ? (isVertical ? frame.midX : frame.midY).rounded()
                    : ((isVertical ? proxy.size.width : proxy.size.height) / 2).rounded()
                let isHalfOpen = region.isActive || (hingeFold?.isHalfOpen == true)
                return ControlFold(
                    isVertical: isVertical,
                    crease: crease,
                    divisionFrame: hasValidFrame ? frame : nil,
                    isHalfOpen: isHalfOpen
                )
            }
        }
        #endif
        return hingeFold
    }
}

/// Reports the open foldable's crease as seen from this view. nil when the device has no
/// hinge, the hinge is closed (the cover panel shows the UI), or the OS is older than iOS 27.1.
struct ControlHingeReader: UIViewRepresentable {
    @Binding var fold: ControlFold?

    func makeUIView(context: Context) -> HingeView {
        let view = HingeView()
        view.onChange = { value in if fold != value { fold = value } }
        return view
    }

    func updateUIView(_ view: HingeView, context: Context) {
        view.onChange = { value in if fold != value { fold = value } }
    }

    final class HingeView: UIView {
        var onChange: ((ControlFold?) -> Void)?
        private var isOpen = false
        private var isHalfOpen = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            #if os(iOS) && compiler(>=6.4)
            if #available(iOS 27.1, *) {
                addInteraction(UIHingeInteraction { [weak self] _, update in
                    guard let self else { return }
                    let status = update.hinge?.status
                    self.isOpen = status == .fullyOpen || status == .partiallyOpen
                    self.isHalfOpen = status == .partiallyOpen
                    self.report()
                })
            }
            #endif
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func updateConstraints() {
            super.updateConstraints()
            report()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        private func report() {
            var value: ControlFold?
            #if os(iOS) && compiler(>=6.4)
            if #available(iOS 27.1, *),
               let region = reservedRegions(kind: .division, options: .includeInactive).first {
                let frame = region.frame
                let hasValidFrame = frame.width > 0 && frame.height > 0
                let isVertical: Bool = hasValidFrame
                    ? (frame.height >= frame.width)
                    : ((window?.bounds.width ?? bounds.width) >= (window?.bounds.height ?? bounds.height))
                let fallbackMid = isVertical ? bounds.midX : bounds.midY
                let crease = hasValidFrame ? (isVertical ? frame.midX : frame.midY).rounded() : fallbackMid.rounded()
                let halfOpen = region.isActive || isHalfOpen
                if isOpen || region.isActive || hasValidFrame {
                    value = ControlFold(
                        isVertical: isVertical,
                        crease: crease,
                        divisionFrame: hasValidFrame ? frame : nil,
                        isHalfOpen: halfOpen
                    )
                }
            } else if isOpen, let window {
                let bounds = window.bounds
                let isVertical = bounds.width >= bounds.height
                let mid = convert(CGPoint(x: bounds.midX, y: bounds.midY), from: window)
                value = ControlFold(
                    isVertical: isVertical,
                    crease: (isVertical ? mid.x : mid.y).rounded(),
                    divisionFrame: nil,
                    isHalfOpen: isHalfOpen
                )
            }
            #else
            if isOpen, let window {
                let bounds = window.bounds
                let isVertical = bounds.width >= bounds.height
                let mid = convert(CGPoint(x: bounds.midX, y: bounds.midY), from: window)
                value = ControlFold(
                    isVertical: isVertical,
                    crease: (isVertical ? mid.x : mid.y).rounded(),
                    divisionFrame: nil,
                    isHalfOpen: isHalfOpen
                )
            }
            #endif
            DispatchQueue.main.async { [weak self] in self?.onChange?(value) }
        }
    }
}

/// A section heading in the suite's meta style: small monospaced caps on the shared text column.
/// `command` is kept for call sites written in the earlier terminal voice; only `label` shows.
struct ControlPrompt: View {
    let command: String
    let label: LocalizedStringKey
    var body: some View {
        ControlMono(text: label, size: 11)
            // Same text column as the lines inside the glass panels below it.
            .padding(.leading, ControlDesign.inset)
            .accessibilityAddTraits(.isHeader)
    }
}

/// `.animation(_:value:)` that turns itself off under Reduce Motion.
private struct ControlAnimation<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

extension View {
    func controlAnimation<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(ControlAnimation(animation: animation, value: value))
    }

    /// Grows a compact control's touch area to the 44 pt minimum without changing how it looks.
    func controlHitTarget() -> some View {
        frame(minWidth: ControlDesign.minTouchTarget, minHeight: ControlDesign.minTouchTarget)
            .contentShape(Rectangle())
    }
}

/// Lines inside a glass block light up under the finger instead of shrinking.
struct ControlRowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(ControlDesign.ink.opacity(configuration.isPressed ? 0.06 : 0))
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// Tiles shrink slightly under the finger instead of flashing.
struct ControlPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// A status dot that breathes while something is live.
struct ControlPulseDot: View {
    var color: Color
    var isLive = true
    var size: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var on = false
    private var shouldAnimate: Bool { isLive && !reduceMotion && scenePhase == .active }
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .background {
                if shouldAnimate {
                    Circle().fill(color.opacity(0.4))
                        .scaleEffect(on ? 2.6 : 1).opacity(on ? 0 : 0.9)
                        .animation(on ? .easeOut(duration: 1.8).repeatForever(autoreverses: false) : nil, value: on)
                }
            }
            .onAppear {
                on = shouldAnimate
            }
            .onChange(of: shouldAnimate) { _, active in
                on = active
            }
            .accessibilityHidden(true)
    }
}

/// Round glass control for the floating top bar (40 pt visual tile inside a 44 pt hit target).
struct ControlGlassIconButton: View {
    let symbol: String
    let label: LocalizedStringKey
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ControlDesign.ink)
                .frame(width: ControlDesign.tile, height: ControlDesign.tile)
                .controlGlass(radius: ControlDesign.tile / 2, interactive: true, emphasis: .control)
                .frame(minWidth: ControlDesign.minTouchTarget, minHeight: ControlDesign.minTouchTarget)
                .contentShape(Circle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(Text(label))
    }
}

/// Sections fade and rise in once, staggered. Reduce Motion skips the travel.
struct ControlAppear: ViewModifier {
    let shown: Bool
    var delay: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 14)
            .animation(.smooth(duration: 0.6).delay(delay), value: shown)
    }
}

extension View {
    func controlAppear(_ shown: Bool, delay: Double = 0) -> some View {
        modifier(ControlAppear(shown: shown, delay: delay))
    }
}

/// Reports live window safe-area insets even inside fullscreen views wrapped with `.ignoresSafeArea(.container)`.
/// Resolves physical left/right to leading/trailing using the view's layout direction (vital for iPhone Duo's vertical bar).
struct ControlSafeAreaInsetsReader: UIViewRepresentable {
    @Binding var insets: EdgeInsets

    func makeUIView(context: Context) -> InsetsView {
        let view = InsetsView()
        view.onChange = { value in if insets != value { insets = value } }
        return view
    }

    func updateUIView(_ view: InsetsView, context: Context) {
        view.onChange = { value in if insets != value { insets = value } }
    }

    final class InsetsView: UIView {
        var onChange: ((EdgeInsets) -> Void)?
        private var lastReported: EdgeInsets?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        private var resolvedWindowInsets: UIEdgeInsets {
            if let win = window { return win.safeAreaInsets }
            for scene in UIApplication.shared.connectedScenes {
                if let ws = scene as? UIWindowScene,
                   ws.activationState == .foregroundActive,
                   let key = ws.windows.first(where: \.isKeyWindow) ?? ws.windows.first {
                    return key.safeAreaInsets
                }
            }
            return .zero
        }

        private func report() {
            // Inside `.ignoresSafeArea(.container)`, SwiftUI zeroes `self.safeAreaInsets` on iOS 17–26.
            // Combine with `window?.safeAreaInsets` so Dynamic Island, Home Indicator, and Duo vertical bars
            // are always respected across iOS 17, 18, 26, and 27.
            let viewInsets = safeAreaInsets
            let winInsets = resolvedWindowInsets
            let top = max(viewInsets.top, winInsets.top)
            let bottom = max(viewInsets.bottom, winInsets.bottom)
            let left = max(viewInsets.left, winInsets.left)
            let right = max(viewInsets.right, winInsets.right)
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let value = EdgeInsets(
                top: top,
                leading: isRTL ? right : left,
                bottom: bottom,
                trailing: isRTL ? left : right
            )
            guard value != lastReported else { return }
            lastReported = value
            DispatchQueue.main.async { [weak self] in self?.onChange?(value) }
        }
    }
}

/// Reports the `UIScreen` of the window scene this view currently occupies (updates automatically
/// when moving between displays or folding/unfolding on iPhone Duo).
struct ControlWindowScreenReader: UIViewRepresentable {
    var onScreenChange: (UIScreen?) -> Void

    func makeUIView(context: Context) -> ScreenView {
        let view = ScreenView()
        view.onScreenChange = onScreenChange
        return view
    }

    func updateUIView(_ view: ScreenView, context: Context) {
        view.onScreenChange = onScreenChange
        view.report()
    }

    final class ScreenView: UIView {
        var onScreenChange: ((UIScreen?) -> Void)?
        private weak var lastReportedScreen: UIScreen?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            registerForTraitChanges([UITraitDisplayScale.self, UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (self: ScreenView, _) in
                self.report()
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            let screen = window?.windowScene?.screen
            guard screen !== lastReportedScreen else { return }
            lastReportedScreen = screen
            DispatchQueue.main.async { [weak self] in self?.onScreenChange?(screen) }
        }
    }
}

/// Compact one-tap copy chip for Mac Terminal commands (e.g. `whoami`, `scutil --get LocalHostName`).
struct ControlCopyCommandChip: View {
    let label: LocalizedStringKey
    let command: String
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            UIPasteboard.general.string = command
            AppHaptics.selection()
            copied = true
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied \(command)"))
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            HStack(spacing: ControlDesign.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ControlDesign.secondary)
                    Text(verbatim: command)
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .foregroundStyle(ControlDesign.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: ControlDesign.gap)
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.bold))
                    Text(copied ? "Copied" : "Copy")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(copied ? ControlDesign.available : ControlDesign.ink)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(
                    (copied ? ControlDesign.available.opacity(0.14) : ControlDesign.ink.opacity(0.08)),
                    in: Capsule()
                )
            }
            .padding(.horizontal, ControlDesign.stack)
            .padding(.vertical, 8)
            .frame(minHeight: 44, alignment: .leading)
            .controlGlass(radius: ControlDesign.innerRadius, interactive: true, emphasis: .control)
        }
        .buttonStyle(ControlPressStyle())
        .onDisappear { resetTask?.cancel() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(copied ? Text("Copied") : Text(verbatim: command))
        .accessibilityHint("Copies this Mac Terminal command to your clipboard")
    }
}

// MARK: - Backwards Compatibility & Adaptive Layout Primitives

enum ControlSheetSizing {
    case form
    case page
}

private struct ControlPresentationSizingModifier: ViewModifier {
    let sizing: ControlSheetSizing

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            switch sizing {
            case .form: content.presentationSizing(.form)
            case .page: content.presentationSizing(.page)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Applies `.presentationSizing(.form / .page)` on iOS 18+ and falls back cleanly on iOS 17.
    func controlPresentationSizing(_ sizing: ControlSheetSizing) -> some View {
        modifier(ControlPresentationSizingModifier(sizing: sizing))
    }

    /// Removes the inline navigation bar title on iOS 18+ while preserving the title for back-button history,
    /// and hides the redundant inline title label cleanly on iOS 17.
    @ViewBuilder
    func controlHideInlineNavigationTitle() -> some View {
        if #available(iOS 18.0, *) {
            toolbar(removing: .title)
        } else {
            toolbar {
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                }
            }
        }
    }
}

extension ToolbarContent {
    /// Marks meaningful text toolbar items `.axisBehavior(.horizontalOnly)` on iOS 27.1+
    /// so they stay horizontal on iPhone Duo instead of failing vertical-bar presentation.
    @ToolbarContentBuilder
    func controlHorizontalOnly() -> some ToolbarContent {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.1, *) {
            self.axisBehavior(.horizontalOnly)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// Wrapping horizontal flow layout for pill rows and multi-action strips.
/// Identical to an HStack when items fit on one line; wraps cleanly on 320–375 pt widths and AX Dynamic Type.
struct ControlFlowLayout: Layout {
    var spacing: CGFloat = ControlDesign.gap
    var rowSpacing: CGFloat = ControlDesign.gap

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widestRow: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil))
            if currentX > 0 && currentX + spacing + size.width > maxWidth {
                widestRow = max(widestRow, currentX)
                currentX = 0
                currentY += rowHeight + rowSpacing
                rowHeight = 0
            }
            if currentX > 0 { currentX += spacing }
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
        }
        widestRow = max(widestRow, currentX)
        let finalWidth = maxWidth.isFinite ? min(widestRow, maxWidth) : widestRow
        return CGSize(width: finalWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX > bounds.minX && (currentX - bounds.minX) + spacing + size.width > maxWidth {
                currentX = bounds.minX
                currentY += rowHeight + rowSpacing
                rowHeight = 0
            }
            if currentX > bounds.minX { currentX += spacing }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: min(size.width, maxWidth), height: size.height)
            )
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// A `Menu` that only rebuilds when its `token` changes.
///
/// Session screens re-render many times per second (stats, renderer, cursor,
/// transfer progress). A plain SwiftUI `Menu` inside such a body is rebuilt on
/// every pass, and UIKit then replaces the open `UIMenu`, which collapses an
/// expanded submenu (e.g. Tools) back to the root while the user is reading it.
/// Wrapping the menu in an `EquatableView` keyed on the values it actually shows
/// keeps the presented menu stable. Actions still run against live state because
/// `@State`/`@StateObject` storage is shared across view-struct copies.
struct ControlStableMenu<Content: View, MenuLabel: View>: View, Equatable {
    let token: AnyHashable
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> MenuLabel

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.token == rhs.token }

    var body: some View {
        Menu(content: content, label: label)
    }
}

extension ControlStableMenu {
    /// Equatable-wrapped instance; use this rather than the bare initializer.
    static func stable(
        token: AnyHashable,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder label: @escaping () -> MenuLabel
    ) -> EquatableView<ControlStableMenu> {
        EquatableView(content: ControlStableMenu(token: token, content: content, label: label))
    }
}

/// Entry shown inside an active session's 2-tap Mac switcher menu.
struct ControlMacSwitchOption: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let symbol: String
    let isCurrent: Bool
}

/// Compact 2-tap Mac switcher pill (`💻 MacBook Pro ⌄`) shown in the session header
/// whenever the user has more than one saved/discovered Mac.
struct ControlMacSwitcherPill: View {
    let currentName: String
    let options: [ControlMacSwitchOption]
    let onSelect: (String) -> Void

    var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    guard !option.isCurrent else { return }
                    AppHaptics.selection()
                    onSelect(option.id)
                } label: {
                    if option.isCurrent {
                        Label("\(option.name) · \(option.subtitle)", systemImage: "checkmark")
                    } else {
                        Label("\(option.name) · \(option.subtitle)", systemImage: option.symbol)
                    }
                }
                .disabled(option.isCurrent)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "laptopcomputer")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ControlDesign.primary)
                Text(currentName)
                    .font(.caption.weight(.semibold).monospaced())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(Color.black.opacity(0.56), in: Capsule())
            .controlGlass(radius: 16, interactive: true, emphasis: .control)
        }
        .accessibilityLabel("Switch Mac")
    }
}

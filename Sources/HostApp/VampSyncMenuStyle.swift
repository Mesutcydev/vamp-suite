// VampSyncMenuStyle.swift
// Reference implementation for the Vamp Sync menu panel redesign.
// Tokens and building blocks only: it takes plain values, not app state.
// Wire it into `VampSyncCompanionPopover` in Sources/HostApp/VampMiniHostApp.swift.
// See README.md in this handoff for layout, behaviour and what moves where.
//
// Compiled into the VampMiniHost and VampSyncAppStore targets. macOS 13+, Swift 5.9.

import SwiftUI
import AppKit
import SharedModels

// MARK: - Tokens

struct VampSyncMenuPalette {
    let colorScheme: ColorScheme
    private var dark: Bool { colorScheme == .dark }

    var panel: Color        { dark ? .hex(0x1E1D1B) : .hex(0xF4F3F0) }
    var primary: Color      { dark ? .hex(0xF2F0EB) : .hex(0x1B1B1B) }
    var secondary: Color    { dark ? .hex(0xA8A49C) : .hex(0x55534E) }
    var tertiary: Color     { dark ? .hex(0x7C786F) : .hex(0x8C8981) }
    var divider: Color      { dark ? .hex(0x34322E) : .hex(0xDCDAD5) }
    var rowHover: Color     { dark ? Color.white.opacity(0.07) : Color.hex(0x1B1B1B).opacity(0.06) }
    var chip: Color         { dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06) }
    var edge: Color         { dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07) }
    var live: Color         { .hex(0x2BD96B) }
    var liveInk: Color      { dark ? .hex(0x5EE592) : .hex(0x1D6B3C) }
    var attention: Color    { .hex(0xF5B014) }
    var attentionInk: Color { dark ? .hex(0xFFCB52) : .hex(0x8A5A00) }
    var idle: Color         { dark ? .hex(0x6E6B66) : .hex(0xA9A6A0) }
    var qrTile: Color       { dark ? .hex(0xF4F3F0) : .white }
    var actionFill: Color   { dark ? .hex(0xF2F0EB) : .hex(0x1B1B1B) }
    var actionInk: Color    { dark ? .hex(0x1B1B1B) : .hex(0xF2F0EB) }
}

enum VampSyncMenuMetrics {
    static let width: CGFloat = 320
    static let panelPadding: CGFloat = 8
    // Measured from the thevamp.app panel (2026-12-11): rows are ~37 pt, the header ~41 pt.
    static let rowPaddingV: CGFloat = 10
    static let rowPaddingH: CGFloat = 12
    static let headerPaddingV: CGFloat = 12
    static let rowRadius: CGFloat = 7
    static let qrCode: CGFloat = 94
    static let qrPadding: CGFloat = 5
    static let qrRadius: CGFloat = 8
    /// Full row width inside the panel padding (320 − 2 × 8).
    static let rowWidth: CGFloat = width - panelPadding * 2
}

enum VampSyncMenuFont {
    // Swap these two for Geist / Geist Mono if you bundle them.
    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Color {
    static func hex(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

// MARK: - Brand

/// The Vamp brand mark from thevamp.app: a speech bubble with two eyes
/// (site SVG, viewBox 28 x 24). Fill it with `FillStyle(eoFill: true)` so the eyes are holes.
struct VampSyncBrandMark: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 28, sy = rect.height / 24
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
        var path = Path()
        path.addRoundedRect(in: CGRect(origin: pt(2, 0), size: CGSize(width: 24 * sx, height: 20 * sy)),
                            cornerSize: CGSize(width: 4 * sx, height: 4 * sy))
        path.move(to: pt(12, 19.9)); path.addLine(to: pt(14, 24)); path.addLine(to: pt(16, 19.9)); path.closeSubpath()
        path.addRect(CGRect(origin: pt(7, 7), size: CGSize(width: 5 * sx, height: 4 * sy)))
        path.addRect(CGRect(origin: pt(16, 7), size: CGSize(width: 5 * sx, height: 4 * sy)))
        return path
    }
}

// MARK: - Status

enum VampSyncMenuStatusTone { case live, attention, idle }

struct VampSyncMenuStatus: View {
    let label: LocalizedStringResource
    let tone: VampSyncMenuStatusTone
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        HStack(spacing: 7) {
            ZStack {
                if tone == .live { Circle().fill(palette.live.opacity(0.28)).frame(width: 14, height: 14) }
                if tone == .live && !reduceMotion {
                    Circle()
                        .fill(palette.live)
                        .frame(width: 8, height: 8)
                        .scaleEffect(pulsing ? 2.1 : 1)
                        .opacity(pulsing ? 0 : 0.6)
                        .animation(
                            pulsing ? .easeOut(duration: 1.8).repeatForever(autoreverses: false) : .default,
                            value: pulsing
                        )
                }
                Circle().fill(dot(palette)).frame(width: 8, height: 8)
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)
            Text(label)
                .font(VampSyncMenuFont.mono(12, .medium))
                .foregroundStyle(ink(palette))
        }
        .onAppear { pulsing = tone == .live && !reduceMotion }
        .vampSyncOnChange(of: tone) { newTone in
            pulsing = newTone == .live && !reduceMotion
        }
        .vampSyncOnChange(of: reduceMotion) { reduced in
            pulsing = tone == .live && !reduced
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Status")
        .accessibilityValue(Text(label))
    }

    private func dot(_ p: VampSyncMenuPalette) -> Color {
        switch tone {
        case .live: return p.live
        case .attention: return p.attention
        case .idle: return p.idle
        }
    }
    private func ink(_ p: VampSyncMenuPalette) -> Color {
        switch tone {
        case .live: return p.liveInk
        case .attention: return p.attentionInk
        case .idle: return p.secondary
        }
    }
}

// MARK: - Rows
//
// A Menu in `.borderlessButton` style (an NSPopUpButton underneath) keeps only the
// label's first Text and centers it: the value and the trailing Spacer are lost.
// Menu rows therefore use `.button` style with a plain button style, which lays
// the label out as a normal row. Give the label `maxWidth: .infinity` so it spans
// the panel's row width.

/// Brand mark (optional, e.g. `VampSyncBrandMark` in `primary`), name, then status.
struct VampSyncMenuHeader<Logo: View>: View {
    let title: String
    let statusLabel: LocalizedStringResource
    let tone: VampSyncMenuStatusTone
    let logo: Logo
    @Environment(\.colorScheme) private var colorScheme

    init(title: String, statusLabel: LocalizedStringResource, tone: VampSyncMenuStatusTone, @ViewBuilder logo: () -> Logo) {
        self.title = title
        self.statusLabel = statusLabel
        self.tone = tone
        self.logo = logo()
    }

    var body: some View {
        HStack(spacing: 8) {
            logo
            Text(title)
                .font(VampSyncMenuFont.text(14, .semibold))
                .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            VampSyncMenuStatus(label: statusLabel, tone: tone)
        }
        .padding(.vertical, VampSyncMenuMetrics.headerPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
    }
}

extension VampSyncMenuHeader where Logo == EmptyView {
    init(title: String, statusLabel: LocalizedStringResource, tone: VampSyncMenuStatusTone) {
        self.init(title: title, statusLabel: statusLabel, tone: tone) { EmptyView() }
    }
}

struct VampSyncMenuDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Rectangle()
            .fill(VampSyncMenuPalette(colorScheme: colorScheme).divider)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .accessibilityHidden(true)
    }
}

enum VampSyncMenuAccessory { case none, menu, push }

/// The content of one menu row. Hovered rows invert like the site: solid ink fill, panel-colored text.
/// Used directly as a Menu label (the app tracks hover there) and inside `VampSyncMenuRow`.
struct VampSyncMenuRowLabel: View {
    let label: LocalizedStringResource
    var value: String? = nil
    var key: String? = nil
    var accessory: VampSyncMenuAccessory = .none
    var labelSecondary = false
    var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        let ink = hovered ? palette.panel : (labelSecondary ? palette.secondary : palette.primary)
        let sub = hovered ? palette.panel.opacity(0.75) : palette.secondary
        let faint = hovered ? palette.panel.opacity(0.65) : palette.tertiary
        HStack(spacing: 6) {
            Text(label)
                .font(VampSyncMenuFont.text(14))
                .foregroundStyle(ink)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(VampSyncMenuFont.text(14))
                    .foregroundStyle(sub)
            }
            if let key {
                Text(vampSyncMenuLeftToRight(key))
                    .font(VampSyncMenuFont.mono(11, .medium))
                    .foregroundStyle(faint)
            }
            switch accessory {
            case .none:
                EmptyView()
            case .menu:
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(faint)
                    .accessibilityHidden(true)
            case .push:
                Image(systemName: "chevron.forward")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(faint)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
        .frame(minHeight: 28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: VampSyncMenuMetrics.rowRadius, style: .continuous)
                .fill(hovered ? palette.primary : Color.clear)
        )
    }
}

/// Label on the left, value on the right. Pass an action to make it a clickable row.
struct VampSyncMenuRow: View {
    let label: LocalizedStringResource
    var value: String? = nil
    var accessory: VampSyncMenuAccessory = .none
    var action: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        let row = VampSyncMenuRowLabel(
            label: label,
            value: value,
            accessory: accessory,
            labelSecondary: action == nil && value == nil,
            hovered: hovering && action != nil
        )

        if let action {
            Button(action: action) { row }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
        } else {
            row.accessibilityElement(children: .combine)
        }
    }
}

/// "Settings…" as a row that opens a native menu. `key` is a short mono hint on the right (the app passes its version).
struct VampSyncMenuSettingsRow<MenuContent: View>: View {
    let key: String?
    let menuContent: MenuContent
    @State private var hovering = false

    init(key: String? = nil, @ViewBuilder menuContent: () -> MenuContent) {
        self.key = key
        self.menuContent = menuContent()
    }

    var body: some View {
        Menu { menuContent } label: {
            VampSyncMenuRowLabel(label: "Settings…", key: key, labelSecondary: true, hovered: hovering)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
        .accessibilityLabel("Vamp Sync settings")
    }
}

// MARK: - Fingerprint

// Fingerprints always read left to right. In an Arabic layout the blocks would otherwise appear
// in reverse order and no longer match the other device's screen.

/// Isolates digits and separators, which have no direction of their own and would flip in Arabic.
func vampSyncMenuLeftToRight(_ value: String) -> String { "\u{2066}\(value)\u{2069}" }

extension View {
    /// Uses the two-argument `onChange` on macOS 14+ without breaking macOS 13 builds.
    @ViewBuilder
    func vampSyncOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self.onChange(of: value) { _, newValue in action(newValue) }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}

func vampSyncMenuChunks(_ fingerprint: String) -> [String] {
    let characters = Array(fingerprint)
    return stride(from: 0, to: characters.count, by: 4).map {
        String(characters[$0..<min($0 + 4, characters.count)])
    }
}

/// This Mac's fingerprint: the first three chunks and a "+N" chip; a click slides the full value in as 4 columns. "Copy fingerprint" in the context menu always copies all of it.
struct VampSyncMenuFingerprintText: View {
    let fingerprint: String
    @State private var expanded: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(fingerprint: String, initiallyExpanded: Bool = false) {
        self.fingerprint = fingerprint
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        let chunks = vampSyncMenuChunks(fingerprint)
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { expanded.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if expanded {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 6, alignment: .leading), count: 4),
                        alignment: .leading,
                        spacing: 3
                    ) {
                        ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                            Text(chunk)
                                .font(VampSyncMenuFont.mono(12.5, .semibold))
                                .foregroundStyle(palette.primary)
                        }
                    }
                    .environment(\.layoutDirection, .leftToRight)
                    .padding(.top, 2)
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    HStack(spacing: 7) {
                        Text(vampSyncMenuLeftToRight(chunks.prefix(3).joined(separator: " ")))
                            .font(VampSyncMenuFont.mono(13, .semibold))
                            .foregroundStyle(palette.primary)
                        if chunks.count > 3 {
                            Text(vampSyncMenuLeftToRight("+\(chunks.count - 3)"))
                                .font(VampSyncMenuFont.mono(11, .medium))
                                .foregroundStyle(palette.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(palette.chip))
                        }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("This Mac's fingerprint")
        .accessibilityValue(vampSyncMenuChunks(fingerprint).joined(separator: " "))
        .accessibilityHint(expanded ? "Hides the full fingerprint" : "Shows the full fingerprint")
        .accessibilityAddTraits(expanded ? .isSelected : [])
    }
}

/// The other device's fingerprint during approval: complete, 4 columns of tiles.
struct VampSyncMenuFingerprintGrid: View {
    let fingerprint: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(Array(vampSyncMenuChunks(fingerprint).enumerated()), id: \.offset) { _, chunk in
                Text(chunk)
                    .font(VampSyncMenuFont.mono(15, .semibold))
                    .foregroundStyle(palette.primary)
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(palette.rowHover))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .textSelection(.enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Device fingerprint")
        .accessibilityValue(vampSyncMenuChunks(fingerprint).joined(separator: " "))
    }
}

// MARK: - Pair section

/// Pass the app's QR view with no margin of its own (`HostBrowserPairingQRCode(pairingURL:accessibilityLabel:size: VampSyncMenuMetrics.qrCode, margin: 0)`) as `qr`.
struct VampSyncMenuPairSection<QR: View>: View {
    let fingerprint: String
    /// Shown in place of the help line for ~1.5 s after a copy, e.g. "Pairing link copied".
    var notice: String? = nil
    @ViewBuilder let qr: QR
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        HStack(alignment: .center, spacing: 14) {
            qr
                .frame(width: VampSyncMenuMetrics.qrCode, height: VampSyncMenuMetrics.qrCode)
                .padding(VampSyncMenuMetrics.qrPadding)
                .background(RoundedRectangle(cornerRadius: VampSyncMenuMetrics.qrRadius, style: .continuous).fill(palette.qrTile))
                .overlay(RoundedRectangle(cornerRadius: VampSyncMenuMetrics.qrRadius, style: .continuous).strokeBorder(palette.edge, lineWidth: 1))
            VStack(alignment: .leading, spacing: 6) {
                Text("Pair a device")
                    .font(VampSyncMenuFont.text(14, .semibold))
                    .foregroundStyle(palette.primary)
                Text(notice ?? String(localized: "Scan with Vamp Control or \(VampProductIdentity.streamName), then check this fingerprint."))
                    .font(VampSyncMenuFont.text(13))
                    .lineSpacing(3)
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VampSyncMenuFingerprintText(fingerprint: fingerprint)
            }
            // The text column takes all the width left of the QR; a trailing Spacer
            // split it and wrapped the help line one word early.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
    }
}

// MARK: - Approval

struct VampSyncMenuApproval: View {
    let deviceName: String
    let fingerprint: String
    /// The user revoked this device earlier: approving undoes that, so say it.
    var wasRevoked = false
    let onReject: () -> Void
    let onApprove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Verify \(deviceName)")
                    .font(VampSyncMenuFont.text(14, .semibold))
                    .foregroundStyle(palette.primary)
                Text("Wants to connect to this Mac. Nothing is shared until you approve.")
                    .font(VampSyncMenuFont.text(13))
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if wasRevoked {
                Label("You revoked this device before. Approve only if you want it back.", systemImage: "exclamationmark.triangle.fill")
                    .font(VampSyncMenuFont.text(12, .semibold))
                    .foregroundStyle(palette.attentionInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VampSyncMenuFingerprintGrid(fingerprint: fingerprint)
            Text("Compare this complete fingerprint with the one shown on the device through a separate trusted channel.")
                .font(VampSyncMenuFont.text(12))
                .foregroundStyle(palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(action: onReject) {
                    Text("Reject").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(VampSyncMenuButtonStyle(fill: palette.rowHover, ink: palette.primary))
                Button(action: onApprove) {
                    Text("Approve").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(VampSyncMenuButtonStyle(fill: palette.actionFill, ink: palette.actionInk))
            }
        }
        .padding(12)
    }
}

struct VampSyncMenuButtonStyle: ButtonStyle {
    let fill: Color
    let ink: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(VampSyncMenuFont.text(13, .semibold))
            .foregroundStyle(ink)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Rectangle())
    }
}

// MARK: - Panel

/// Follows the language the app is showing. macOS mirrors an app only when the whole system is
/// right to left, so Arabic picked for this app alone would keep a left-to-right panel.
private let vampSyncMenuDirection: LayoutDirection =
    Locale.Language(identifier: Bundle.main.preferredLocalizations.first ?? "en").characterDirection == .rightToLeft
        ? .rightToLeft : .leftToRight

struct VampSyncMenuPanel<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(VampSyncMenuMetrics.panelPadding)
            .frame(width: VampSyncMenuMetrics.width)
            .background(VampSyncMenuPalette(colorScheme: colorScheme).panel)
            .environment(\.layoutDirection, vampSyncMenuDirection)
    }
}

// MARK: - Preview (sample values only)

private struct VampSyncMenuSample: View {
    var approving = false
    var body: some View {
        VampSyncMenuPanel {
            if approving {
                VampSyncMenuHeader(title: "Vamp Sync", statusLabel: "Approval needed", tone: .attention) {
                    VampSyncBrandMark().fill(Color.primary, style: FillStyle(eoFill: true)).frame(width: 19, height: 16)
                }
                VampSyncMenuDivider()
                VampSyncMenuApproval(
                    deviceName: "iPad",
                    fingerprint: "7F2AC19E04BDE61D93A0B7C25F1E8D46",
                    onReject: {}, onApprove: {}
                )
            } else {
                VampSyncMenuHeader(title: "Vamp Sync", statusLabel: "Ready", tone: .live) {
                    VampSyncBrandMark().fill(Color.primary, style: FillStyle(eoFill: true)).frame(width: 19, height: 16)
                }
                VampSyncMenuDivider()
                VampSyncMenuRow(label: "Network", value: "Local Wi-Fi", accessory: .menu, action: {})
                VampSyncMenuRow(label: "Paired devices", value: "2", accessory: .push, action: {})
                VampSyncMenuDivider()
                VampSyncMenuPairSection(fingerprint: "7F2AC19E04BD") {
                    Image(systemName: "qrcode").resizable().foregroundStyle(.black)
                }
            }
            VampSyncMenuDivider()
            VampSyncMenuSettingsRow(key: "4.0.0 · 98") {
                Button("Start host") {}
                Button("Access…") {}
                Divider()
                Button("Quit Vamp Sync") {}
            }
        }
    }
}

struct VampSyncMenuStyle_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            VampSyncMenuSample().preferredColorScheme(.light)
            VampSyncMenuSample().preferredColorScheme(.dark)
            VampSyncMenuSample(approving: true).preferredColorScheme(.light)
        }
    }
}

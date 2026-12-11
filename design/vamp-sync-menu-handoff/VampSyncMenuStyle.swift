// VampSyncMenuStyle.swift
// Reference implementation for the Vamp Sync menu panel redesign.
// Tokens and building blocks only: it takes plain values, not app state.
// Wire it into `VampSyncCompanionPopover` in Sources/HostApp/VampMiniHostApp.swift.
// See README.md in this handoff for layout, behaviour and what moves where.
//
// Not compiled against the app target. Written for macOS 13+, Swift 5.9.

import SwiftUI
import AppKit

// MARK: - Tokens

struct VampSyncMenuPalette {
    let colorScheme: ColorScheme
    private var dark: Bool { colorScheme == .dark }

    var panel: Color        { dark ? .hex(0x1F1F1E) : .hex(0xF4F3F0) }
    var primary: Color      { dark ? .hex(0xF2F0EB) : .hex(0x1B1B1B) }
    var secondary: Color    { dark ? .hex(0xA8A49C) : .hex(0x55534E) }
    var divider: Color      { dark ? .hex(0x34332F) : .hex(0xDCDAD5) }
    var rowHover: Color     { dark ? Color.white.opacity(0.07) : Color.hex(0x1B1B1B).opacity(0.06) }
    var live: Color         { .hex(0x2BD96B) }
    var liveInk: Color      { dark ? .hex(0x5EE592) : .hex(0x1D6B3C) }
    var attention: Color    { .hex(0xF5B014) }
    var attentionInk: Color { dark ? .hex(0xFFCB52) : .hex(0x8A5A00) }
    var idle: Color         { dark ? .hex(0x6E6B66) : .hex(0xA9A6A0) }
    var qrTile: Color       { .white }
    var actionFill: Color   { dark ? .hex(0xF2F0EB) : .hex(0x1B1B1B) }
    var actionInk: Color    { dark ? .hex(0x1B1B1B) : .hex(0xF2F0EB) }
}

enum VampSyncMenuMetrics {
    static let width: CGFloat = 320
    static let panelPadding: CGFloat = 8
    static let rowPaddingV: CGFloat = 8
    static let rowPaddingH: CGFloat = 12
    static let headerPaddingV: CGFloat = 10
    static let rowRadius: CGFloat = 6
    static let qrCode: CGFloat = 92
    static let qrPadding: CGFloat = 6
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

// MARK: - Status

enum VampSyncMenuStatusTone { case live, attention, idle }

struct VampSyncMenuStatus: View {
    let label: String
    let tone: VampSyncMenuStatusTone
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        HStack(spacing: 6) {
            ZStack {
                if tone == .live && !reduceMotion {
                    Circle()
                        .fill(palette.live)
                        .frame(width: 8, height: 8)
                        .scaleEffect(pulsing ? 2.1 : 1)
                        .opacity(pulsing ? 0 : 0.6)
                        .animation(.easeOut(duration: 1.8).repeatForever(autoreverses: false), value: pulsing)
                }
                Circle().fill(dot(palette)).frame(width: 8, height: 8)
            }
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
            Text(label)
                .font(VampSyncMenuFont.mono(12, .medium))
                .foregroundStyle(ink(palette))
        }
        .onAppear { pulsing = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Status")
        .accessibilityValue(label)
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
// Device fix (2026-12-11): a Menu measures its label at ideal size, where a
// trailing Spacer collapses to its minimum and macOS centers the label. Menu
// labels that should read as full-width rows carry an explicit row width
// (`rowWidth`, the panel width minus the panel padding).

struct VampSyncMenuHeader: View {
    let title: String
    let statusLabel: String
    let tone: VampSyncMenuStatusTone
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack {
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

/// Label on the left, value on the right. Pass an action to make it a clickable row.
struct VampSyncMenuRow: View {
    let label: String
    var value: String? = nil
    var action: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        let palette = VampSyncMenuPalette(colorScheme: colorScheme)
        let content = HStack {
            Text(label)
                .font(VampSyncMenuFont.text(14))
                .foregroundStyle(action == nil && value == nil ? palette.secondary : palette.primary)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(VampSyncMenuFont.text(14))
                    .foregroundStyle(palette.secondary)
            }
        }
        .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
        .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: VampSyncMenuMetrics.rowRadius, style: .continuous)
                .fill(hovering && action != nil ? palette.rowHover : .clear)
        )

        if let action {
            Button(action: action) { content }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}

/// "Settings…" as a row that opens a native menu (the existing footer menu content).
struct VampSyncMenuSettingsRow<MenuContent: View>: View {
    @ViewBuilder let menuContent: MenuContent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Menu { menuContent } label: {
            HStack {
                Text("Settings…")
                    .font(VampSyncMenuFont.text(14))
                    .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).secondary)
                Spacer()
            }
            .padding(.vertical, VampSyncMenuMetrics.rowPaddingV)
            .padding(.horizontal, VampSyncMenuMetrics.rowPaddingH)
            .frame(width: VampSyncMenuMetrics.rowWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("Vamp Sync settings")
    }
}

// MARK: - Fingerprint

func vampSyncMenuChunks(_ fingerprint: String) -> [String] {
    let characters = Array(fingerprint)
    return stride(from: 0, to: characters.count, by: 4).map {
        String(characters[$0..<min($0 + 4, characters.count)])
    }
}

/// This Mac's fingerprint, inline: chunks of 4 separated by spaces, wrapping as needed. Never truncated.
struct VampSyncMenuFingerprintText: View {
    let fingerprint: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(vampSyncMenuChunks(fingerprint).joined(separator: " "))
            .font(VampSyncMenuFont.mono(13, .semibold))
            .foregroundStyle(VampSyncMenuPalette(colorScheme: colorScheme).primary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityLabel("This Mac's fingerprint")
            .accessibilityValue(fingerprint)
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
        .textSelection(.enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Device fingerprint")
        .accessibilityValue(fingerprint)
    }
}

// MARK: - Pair section

/// Pass the app's QR view (`HostBrowserPairingQRCode(pairingURL:accessibilityLabel:size: 92)`) as `qr`.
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
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(palette.qrTile))
            VStack(alignment: .leading, spacing: 6) {
                Text("Pair a device")
                    .font(VampSyncMenuFont.text(14, .semibold))
                    .foregroundStyle(palette.primary)
                Text(notice ?? "Scan with Vamp Control, then check this fingerprint.")
                    .font(VampSyncMenuFont.text(13))
                    .lineSpacing(5)
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VampSyncMenuFingerprintText(fingerprint: fingerprint)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }
}

// MARK: - Approval

struct VampSyncMenuApproval: View {
    let deviceName: String
    let fingerprint: String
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

struct VampSyncMenuPanel<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(VampSyncMenuMetrics.panelPadding)
            .frame(width: VampSyncMenuMetrics.width)
            .background(VampSyncMenuPalette(colorScheme: colorScheme).panel)
    }
}

// MARK: - Preview (sample values only)

private struct VampSyncMenuSample: View {
    var approving = false
    var body: some View {
        VampSyncMenuPanel {
            if approving {
                VampSyncMenuHeader(title: "Vamp Sync", statusLabel: "Approval needed", tone: .attention)
                VampSyncMenuDivider()
                VampSyncMenuApproval(
                    deviceName: "iPad",
                    fingerprint: "7F2AC19E04BDE61D93A0B7C25F1E8D46",
                    onReject: {}, onApprove: {}
                )
            } else {
                VampSyncMenuHeader(title: "Vamp Sync", statusLabel: "Ready", tone: .live)
                VampSyncMenuDivider()
                VampSyncMenuRow(label: "Network", value: "Local Wi-Fi", action: {})
                VampSyncMenuRow(label: "Paired devices", value: "2", action: {})
                VampSyncMenuDivider()
                VampSyncMenuPairSection(fingerprint: "7F2AC19E04BD") {
                    Image(systemName: "qrcode").resizable().foregroundStyle(.black)
                }
            }
            VampSyncMenuDivider()
            VampSyncMenuSettingsRow {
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

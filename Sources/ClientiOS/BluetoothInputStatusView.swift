import SwiftUI

/// Full-screen-friendly sheet showing Bluetooth input device status,
/// live modifier-key state, and sensitivity controls.
struct BluetoothInputStatusView: View {
    @ObservedObject var controller: BluetoothInputController
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    deviceCard
                    if controller.isKeyboardConnected {
                        modifierCard
                    }
                    if controller.isMouseConnected {
                        sensitivityCard
                    }
                    helpCard
                }
                .frame(maxWidth: 600)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .background(PR.bg.ignoresSafeArea())
            .navigationTitle("Bluetooth Input")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") {
                        onDismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: - Device card

    private var deviceCard: some View {
        PRCard("devices") {
            deviceRow(
                icon: "keyboard",
                label: "keyboard",
                name: controller.keyboardName,
                connected: controller.isKeyboardConnected
            )
            Divider().overlay(PR.border)
            deviceRow(
                icon: "computermouse",
                label: "mouse",
                name: controller.mouseName,
                connected: controller.isMouseConnected
            )
        }
    }

    private func deviceRow(icon: String, label: String, name: String, connected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundColor(connected ? PR.accent : PR.dim)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .foregroundColor(PR.fg)
                Text(connected ? name : "not connected")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(connected ? PR.dim : PR.dim.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            statusDot(connected: connected)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func statusDot(connected: Bool) -> some View {
        Circle()
            .fill(connected ? PR.accent : PR.dim.opacity(0.3))
            .frame(width: 8, height: 8)
    }

    // MARK: - Modifier key state card

    private var modifierCard: some View {
        PRCard("active modifiers") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    modifierPill("⌘ cmd",  active: controller.activeModifiers.contains(.command))
                    modifierPill("⇧ shift", active: controller.activeModifiers.contains(.shift))
                    modifierPill("⌥ opt",  active: controller.activeModifiers.contains(.option))
                    modifierPill("⌃ ctrl", active: controller.activeModifiers.contains(.control))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private func modifierPill(_ label: String, active: Bool) -> some View {
        Text(label)
            .font(.system(.caption2, design: .monospaced).weight(.semibold))
            .foregroundColor(active ? PR.bg : PR.dim)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(active ? PR.accent : PR.bg2, in: Capsule())
            .overlay(Capsule().strokeBorder(active ? PR.accent.opacity(0.4) : PR.border))
    }

    // MARK: - Sensitivity card

    private var sensitivityCard: some View {
        PRCard("sensitivity") {
            VStack(spacing: 0) {
                sensitivityRow(
                    label: "pointer",
                    icon: "cursorarrow.motionlines",
                    value: $controller.mouseSensitivity
                )
                Divider().overlay(PR.border)
                sensitivityRow(
                    label: "scroll",
                    icon: "scroll",
                    value: $controller.scrollSensitivity
                )
            }
        }
    }

    private func sensitivityRow(label: String, icon: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundColor(PR.dim)
                Text(label)
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .foregroundColor(PR.fg)
                Spacer()
                Text(String(format: "%.1f×", value.wrappedValue))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(PR.accent)
            }
            Slider(value: value, in: 0.25...3.0, step: 0.25)
                .tint(PR.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Help card

    private var helpCard: some View {
        PRCard("pairing") {
            VStack(alignment: .leading, spacing: 8) {
                helpLine("Pair your Bluetooth keyboard or mouse in iOS Settings → Bluetooth.")
                helpLine("Once connected it is detected automatically — no setup needed here.")
                helpLine("Modifier keys (⌘ ⇧ ⌥ ⌃) are tracked live and combined with keystrokes.")
                helpLine("Mouse movement uses relative delta — works regardless of iPhone orientation.")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func helpLine(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("·")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(PR.dim)
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(PR.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if canImport(UIKit)
import SwiftUI

/// Read frame freshness at render time, rather than caching a stale Boolean between polls.
enum AppStreamVideoHealth {
    static func isStalled(lastDecodedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let lastDecodedAt else { return true }
        return now - lastDecodedAt > 5
    }

    static func needsRecovery(lastDecodedAt: TimeInterval?, startedAt: TimeInterval, now: TimeInterval) -> Bool {
        now - startedAt > 5 && isStalled(lastDecodedAt: lastDecodedAt, now: now)
    }
}

/// Stands at the top left, clear of the zoom button on the right.
struct AppStreamVideoRecoveryBar: View {
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Label("Video delayed", systemImage: "wifi.exclamationmark").foregroundStyle(.white.opacity(0.88))
            Button(action: onRetry) {
                Text("Retry").fontWeight(.semibold).foregroundStyle(.white)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(.white.opacity(0.2), in: Capsule())
                    .frame(minHeight: AppHostMetrics.iconControlTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Retry video")
        }
        .font(.subheadline)
        .fontDesign(nil)
        .lineLimit(1).minimumScaleFactor(0.8)
        .padding(.leading, 14).padding(.trailing, 8)
        .appStreamGlass()
        .padding(.leading, AppStreamChromeBar.edgeInset).padding(.trailing, 92)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
    }
}

struct AppStreamGestureHelpView: View {
    var isViewOnly = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !isViewOnly {
                    Section("Control the Mac") {
                        row("hand.tap", "Click", "Tap once to click. Tap twice to double-click.")
                        row("hand.point.up.left", "Right-click", "Tap with two fingers.")
                        row("arrow.up.arrow.down", "Scroll", "Slide two fingers up or down.")
                        row("hand.draw", "Drag", "Touch and hold, then move. Lift to release.")
                        row("keyboard", "Type", "Tap Keyboard to type in the Mac app.")
                    }
                }
                Section {
                    row("viewfinder", "Zoom and move", "Tap Adjust, then pinch to zoom or drag to move the picture. Tap Done to go back to the Mac.")
                    row("1.circle", "Back to actual size", "Tap the zoom level at the top.")
                    if !isViewOnly {
                        row("aspectratio", "Reshape the Mac window", "In Size, Adaptive resize fits the window to this screen. Original Size leaves it as it is on the Mac.")
                    }
                    row("chevron.down", "Hide the controls", "Swipe the bar down, or choose Hide controls in More.")
                } header: {
                    Text("Adjust the picture")
                } footer: {
                    Text(isViewOnly ? "These adjustments change only the picture on this device. The Mac window stays as it is."
                         : "Only Size changes the window on the Mac.")
                }
            }
            .navigationTitle("Gestures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(.primary)
        .fontDesign(nil)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
    }
}

#endif

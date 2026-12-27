import CoreGraphics
import SwiftUI

/// Dedicated spatial window scene rendering one streamed macOS application window.
struct VampVisionSpatialWindowView: View {
    @EnvironmentObject private var store: VampVisionSessionStore
    @Environment(\.dismissWindow) private var dismissWindow

    let target: VampVisionWindowTarget?

    private var isActiveTarget: Bool {
        guard let target else { return false }
        return store.activeWindowTarget?.id == target.id
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.85)

            if let target {
                if isActiveTarget, let frame = store.latestFrameImage {
                    Image(decorative: frame, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text(target.displayTitle)
                            .font(.title2.weight(.semibold))
                        Text(isActiveTarget
                             ? "Waiting for video frames from \(target.hostName)…"
                             : "Window paused while another spatial window is active.")
                            .foregroundStyle(.secondary)
                        if !isActiveTarget {
                            Button("Focus Stream Here") {
                                store.focusSpatialTarget(target)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(32)
                }
            } else {
                ContentUnavailableView(
                    "No Window Target",
                    systemImage: "macwindow.badge.plus",
                    description: Text("Open a Mac application window from the Vamp Vision hub.")
                )
            }
        }
        .onAppear {
            if let target, store.connectionState.isConnected {
                store.focusSpatialTarget(target)
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom)) {
            if let target {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(target.displayTitle)
                            .font(.headline)
                        Text(target.hostName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Divider()
                        .frame(height: 22)

                    if !isActiveTarget {
                        Button {
                            store.focusSpatialTarget(target)
                        } label: {
                            Label("Focus", systemImage: "play.fill")
                        }
                    }

                    Button {
                        store.requestKeyframe()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        dismissWindow()
                    } label: {
                        Label("Close", systemImage: "xmark")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .glassBackgroundEffect()
            }
        }
    }
}

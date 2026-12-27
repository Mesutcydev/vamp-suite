import SwiftUI

/// A short, dismissible cold-launch signature. Discovery starts underneath it.
/// Returning from the background never replays the sequence.
struct ControlLaunchView: View {
    let finish: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var connected = false
    @State private var typeVisible = false

    var body: some View {
        Button(action: finish) {
            GeometryReader { proxy in
                let isCompactHeight = proxy.size.height < 460
                let markSize: CGFloat = isCompactHeight ? 88 : 132
                let wordmarkSize: CGFloat = isCompactHeight ? 30 : 40
                ZStack {
                    ControlBackground()
                    VStack(spacing: isCompactHeight ? 18 : 30) {
                        ControlLaunchMark(connected: connected, reduceMotion: reduceMotion)
                            .frame(width: markSize, height: markSize)

                        VStack(spacing: 10) {
                            ControlSerifWordmark(size: wordmarkSize)
                            Text("YOUR MAC, WITHIN REACH")
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                .tracking(2.2)
                                .foregroundStyle(ControlDesign.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(.horizontal, ControlDesign.gutter)
                        .opacity(typeVisible ? 1 : 0)
                        .offset(y: reduceMotion || typeVisible ? 0 : 7)
                    }
                    .offset(y: isCompactHeight ? -8 : -24)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open Vamp Control")
        .accessibilityIdentifier("control.launch")
        .task {
            // VoiceOver users go straight to the usable, labelled home screen.
            guard !voiceOverEnabled else { finish(); return }
            let gate = LaunchResumeGate()
            do {
                // Give the initial drawing a frame before changing its targets.
                // Wait for SwiftUI's actual completion, not a wall-clock timer
                // that can expire while a cold launch is still doing layout.
                try await Task.sleep(for: .milliseconds(60))
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        if Task.isCancelled {
                            continuation.resume()
                            return
                        }
                        gate.set(continuation)
                        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.62),
                                      completionCriteria: .logicallyComplete) {
                            connected = true
                            typeVisible = true
                        } completion: {
                            gate.resume()
                        }
                    }
                } onCancel: {
                    gate.resume()
                }
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(reduceMotion ? 80 : 280))
            } catch { return }
            finish()
        }
    }
}

/// Ensures the SwiftUI animation completion continuation resumes exactly once even on cancellation.
private final class LaunchResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    func set(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if resumed {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume() {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}

private struct ControlLaunchMark: View {
    let connected: Bool
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { proxy in
            let strokeWidth = max(4, min(proxy.size.width, proxy.size.height) * (12.375 / 132.0))
            ZStack {
                ControlWindowContour(isHandheld: false)
                    .trim(from: 0, to: connected || reduceMotion ? 1 : 0.28)
                    .stroke(ControlDesign.accent, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))

                ControlWindowContour(isHandheld: true)
                    .stroke(ControlDesign.accent, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))
                    .opacity(connected ? 1 : 0)
                    .offset(x: connected || reduceMotion ? 0 : 20, y: connected || reduceMotion ? 0 : 14)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ControlWindowContour: Shape {
    let isHandheld: Bool

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 64
        return Path(isHandheld ? ControlMarkGeometry.handheld() : ControlMarkGeometry.desktop())
            .applying(CGAffineTransform(scaleX: scale, y: scale))
            .applying(CGAffineTransform(translationX: rect.midX - 32 * scale,
                                       y: rect.midY - 32 * scale))
    }
}

#Preview("Opening · Light") {
    ControlLaunchView(finish: {}).preferredColorScheme(.light)
}

#Preview("Opening · Dark") {
    ControlLaunchView(finish: {}).preferredColorScheme(.dark)
}

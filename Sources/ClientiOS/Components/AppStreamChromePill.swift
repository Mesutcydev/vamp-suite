import SwiftUI

/// Where the control bar sits, shared by the bar and the surfaces that keep the picture clear of it.
enum AppStreamChromeBar {
    static let height: CGFloat = 56
    static let edgeInset: CGFloat = 16

    /// Like the system tab bar, it reaches a little into the home indicator's space, but never
    /// onto the indicator, whose top is about 14 points up (the inset is only 20 in landscape).
    static func bottomGap(safeAreaBottom: CGFloat) -> CGFloat { safeAreaBottom > 0 ? max(safeAreaBottom - 10, 17) : 10 }

    /// How much of the stream surface the bar takes, so the picture is never laid out under it.
    static func reservedBand(safeAreaBottom: CGFloat) -> CGFloat { height + bottomGap(safeAreaBottom: safeAreaBottom) + 8 }
}

/// Clear, colorless glass. Under the picture there is only black, which gives glass nothing to
/// bend, so a faint fill and a bright rim show its edge.
private struct AppStreamChromeGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        surface(content)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.08)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder private func surface(_ content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(white: 0.14), in: shape)
        } else {
            #if os(iOS) && compiler(>=6.2)
            if #available(iOS 26.0, *) {
                // The shade keeps white symbols readable over a white window.
                content.background(.white.opacity(0.1), in: shape).background(.black.opacity(0.55), in: shape)
                    .glassEffect(.clear.interactive(), in: shape)
            } else {
                content.background(.ultraThinMaterial, in: shape)
            }
            #else
            content.background(.ultraThinMaterial, in: shape)
            #endif
        }
    }
}

extension View {
    /// The home indicator's space, without the keyboard's. The video surface draws under it and
    /// so reads zero there; measure it from outside.
    func onBottomInsetChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.onChange(of: proxy.safeAreaInsets.bottom, initial: true) { action($1) }
            }
            .ignoresSafeArea(.keyboard)
        }
    }

    /// A sentence over the picture, above the bar.
    func appStreamNotice() -> some View {
        font(.footnote).fontDesign(nil).foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .appStreamGlass(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 24)
    }

    func appStreamGlass(_ shape: some InsettableShape = Capsule()) -> some View { modifier(AppStreamChromeGlass(shape: shape)) }
}

/// The control bar over a streamed app, built like the iPhone's own tab bar: the way back on the
/// left, the tools in one capsule, everything else behind More on the right. Nothing scrolls, so
/// nothing is ever cut off. A swipe down puts the bar away.
struct AppStreamChromePill<Leading: View, Content: View, Trailing: View>: View {
    let onHide: () -> Void
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var content: () -> Content
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            leading()
            HStack(spacing: 0) { content() }
                .padding(.horizontal, 4)
                .appStreamGlass()
            trailing()
        }
        .frame(height: AppStreamChromeBar.height)
        .fontDesign(.default)
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity)
        .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { drag in
            if drag.translation.height > 24, drag.translation.height > abs(drag.translation.width) { onHide() }
        })
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Hide controls", onHide)
    }
}

/// One control in the bar: a symbol with its name under it.
struct AppStreamChromeButton: View {
    let title: LocalizedStringKey
    let systemName: String
    var isActive = false
    /// The round ones stand beside the capsule on glass of their own.
    var isRound = false
    var accessibilityLabel: LocalizedStringKey?
    var accessibilityValue: LocalizedStringKey?
    let action: () -> Void

    var body: some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            AppStreamChromeLabel(title: title, systemName: systemName, isActive: isActive, isRound: isRound)
        }
        .buttonStyle(AppStreamChromeKeyStyle())
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(accessibilityValue.map { Text($0) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// A control in the bar that opens choices.
struct AppStreamChromeMenu<MenuContent: View>: View {
    let title: LocalizedStringKey
    let systemName: String
    var isActive = false
    var isRound = false
    var accessibilityLabel: LocalizedStringKey?
    var accessibilityValue: LocalizedStringKey?
    @ViewBuilder var menuContent: () -> MenuContent

    var body: some View {
        Menu {
            menuContent()
        } label: {
            AppStreamChromeLabel(title: title, systemName: systemName, isActive: isActive, isRound: isRound)
        }
        .buttonStyle(AppStreamChromeKeyStyle())
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(accessibilityValue.map { Text($0) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct AppStreamChromeLabel: View {
    let title: LocalizedStringKey
    let systemName: String
    let isActive: Bool
    let isRound: Bool

    var body: some View {
        let label = VStack(spacing: 2) {
            Image(systemName: systemName).font(.system(size: 17, weight: .medium)).frame(height: 22)
                .contentTransition(.symbolEffect(.replace))
            Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(.white.opacity(isActive ? 1 : 0.88))

        if isRound {
            label.padding(.horizontal, 6)
                .frame(width: AppStreamChromeBar.height, height: AppStreamChromeBar.height)
                .background(.white.opacity(isActive ? 0.2 : 0), in: Circle())
                .appStreamGlass(Circle())
                .contentShape(Circle())
        } else {
            label.padding(.horizontal, 3)
                // The bar's full height takes the tap: a missed one must never land on the Mac.
                .frame(minWidth: 44, maxWidth: 76, minHeight: AppStreamChromeBar.height, maxHeight: AppStreamChromeBar.height)
                .background { Capsule().fill(.white.opacity(isActive ? 0.2 : 0)).padding(.vertical, 4) }
                .contentShape(Rectangle())
        }
    }
}

private struct AppStreamChromeKeyStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .animation(reduceMotion ? nil : StreamDesign.spring, value: configuration.isPressed)
    }
}

/// Brings the bar back. It stands where More was.
struct AppStreamChromeRevealButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.up").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white.opacity(0.88))
                .frame(width: AppHostMetrics.iconControlTarget, height: AppHostMetrics.iconControlTarget)
                .appStreamGlass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(AppStreamChromeKeyStyle())
        .accessibilityLabel("Show remote controls")
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// Undoes a zoom or pan of the picture on this device.
struct AppStreamZoomResetButton: View {
    let zoom: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(verbatim: Double(zoom).formatted(.number.precision(.fractionLength(0...1))) + "×").monospacedDigit()
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).opacity(0.7)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 13)
            .frame(height: 34)
            .appStreamGlass()
            .frame(minWidth: AppHostMetrics.iconControlTarget, minHeight: AppHostMetrics.iconControlTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppStreamChromeKeyStyle())
        .fontDesign(.default)
        .accessibilityLabel("Reset zoom")
        .accessibilityValue("Currently zoomed to \(Int(zoom * 100)) percent")
    }
}

/// Fit, zoom and Picture in Picture side by side in the options menu, closest to the thumb.
struct AppStreamPictureActions: View {
    @ObservedObject var pictureInPicture: RemotePictureInPictureController
    let onFit: () -> Void
    let onZoom: () -> Void

    var body: some View {
        ControlGroup {
            Button("Fit", systemImage: "arrow.down.right.and.arrow.up.left", action: onFit)
                .accessibilityLabel("Fit window")
            Button("Zoom 2×", systemImage: "plus.magnifyingglass", action: onZoom)
                .accessibilityLabel("Larger text (2×)")
            if RemotePictureInPictureController.isSupported {
                Button("PiP", systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter") {
                    AppHaptics.selection()
                    pictureInPicture.toggle()
                }
                .accessibilityLabel(pictureInPicture.isActive ? "Exit Picture in Picture" : "Picture in Picture")
                .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
            }
        }
    }
}

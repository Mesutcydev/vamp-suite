#if canImport(UIKit)
import SwiftUI
import UIKit

/// One entry in a `ControlUIKitMenu`.
///
/// Session screens re-render many times per second (video stats, renderer,
/// cursor, transfer progress). A SwiftUI `Menu` rebuilds its `UIMenu` on those
/// passes, and UIKit then swaps the presented menu, which collapses an open
/// submenu such as Tools back to the root while the user is using it.
/// `ControlUIKitMenu` builds a plain `UIMenu` once, at the moment it opens, and
/// never replaces it while it is on screen, so view updates cannot reset it.
struct ControlMenuItem {
    enum Kind {
        case action(() -> Void)
        case submenu([ControlMenuItem])
        case section([ControlMenuItem])
    }

    var title: String
    var systemImage: String?
    var isDestructive = false
    var isDisabled = false
    var isChecked = false
    var kind: Kind

    static func action(
        _ title: String,
        systemImage: String? = nil,
        isDestructive: Bool = false,
        isDisabled: Bool = false,
        isChecked: Bool = false,
        _ handler: @escaping () -> Void
    ) -> ControlMenuItem {
        ControlMenuItem(
            title: title, systemImage: systemImage, isDestructive: isDestructive,
            isDisabled: isDisabled, isChecked: isChecked, kind: .action(handler)
        )
    }

    static func submenu(
        _ title: String,
        systemImage: String? = nil,
        @ControlMenuBuilder _ children: () -> [ControlMenuItem]
    ) -> ControlMenuItem {
        ControlMenuItem(title: title, systemImage: systemImage, kind: .submenu(children()))
    }

    /// Inline group drawn with separators (the UIKit equivalent of `Divider`/`Section`).
    static func section(
        _ title: String = "",
        @ControlMenuBuilder _ children: () -> [ControlMenuItem]
    ) -> ControlMenuItem {
        ControlMenuItem(title: title, kind: .section(children()))
    }
}

@resultBuilder
enum ControlMenuBuilder {
    static func buildExpression(_ item: ControlMenuItem) -> [ControlMenuItem] { [item] }
    static func buildExpression(_ items: [ControlMenuItem]) -> [ControlMenuItem] { items }
    static func buildBlock(_ parts: [ControlMenuItem]...) -> [ControlMenuItem] { parts.flatMap { $0 } }
    static func buildOptional(_ part: [ControlMenuItem]?) -> [ControlMenuItem] { part ?? [] }
    static func buildEither(first: [ControlMenuItem]) -> [ControlMenuItem] { first }
    static func buildEither(second: [ControlMenuItem]) -> [ControlMenuItem] { second }
    static func buildArray(_ parts: [[ControlMenuItem]]) -> [ControlMenuItem] { parts.flatMap { $0 } }
    static func buildLimitedAvailability(_ part: [ControlMenuItem]) -> [ControlMenuItem] { part }
}

/// A SwiftUI label that opens a UIKit menu built lazily from `items` on every open.
struct ControlUIKitMenu<MenuLabel: View>: View {
    private let items: () -> [ControlMenuItem]
    private let accessibilityLabel: String?
    private let label: MenuLabel

    init(
        accessibilityLabel: String? = nil,
        @ControlMenuBuilder items: @escaping () -> [ControlMenuItem],
        @ViewBuilder label: () -> MenuLabel
    ) {
        self.items = items
        self.accessibilityLabel = accessibilityLabel
        self.label = label()
    }

    var body: some View {
        label
            .accessibilityHidden(true)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .overlay {
                ControlMenuButtonRepresentable(items: items, accessibilityLabel: accessibilityLabel)
                    .frame(minWidth: 44, minHeight: 44)
            }
    }
}

private struct ControlMenuButtonRepresentable: UIViewRepresentable {
    let items: () -> [ControlMenuItem]
    let accessibilityLabel: String?

    final class Coordinator {
        var items: () -> [ControlMenuItem]
        init(items: @escaping () -> [ControlMenuItem]) { self.items = items }
    }

    func makeCoordinator() -> Coordinator { Coordinator(items: items) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        button.backgroundColor = .clear
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = accessibilityLabel
        button.accessibilityTraits = [.button]
        let coordinator = context.coordinator
        // `uncached` asks for fresh children every time the menu opens. The menu
        // object itself is assigned once and never replaced, so SwiftUI updates
        // while the menu is open cannot rebuild or collapse it.
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator] completion in
                guard let coordinator else {
                    completion([])
                    return
                }
                completion(coordinator.items().map(Self.makeElement))
            },
        ])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        // Only refresh the provider; never touch `button.menu` here.
        context.coordinator.items = items
        button.accessibilityLabel = accessibilityLabel
    }

    private static func makeElement(_ item: ControlMenuItem) -> UIMenuElement {
        let image = item.systemImage.flatMap { UIImage(systemName: $0) }
        switch item.kind {
        case .action(let handler):
            var attributes: UIMenuElement.Attributes = []
            if item.isDestructive { attributes.insert(.destructive) }
            if item.isDisabled { attributes.insert(.disabled) }
            return UIAction(
                title: item.title,
                image: image,
                attributes: attributes,
                state: item.isChecked ? .on : .off
            ) { _ in
                // Run after the menu dismissal so state changes do not race it.
                DispatchQueue.main.async { handler() }
            }
        case .submenu(let children):
            return UIMenu(title: item.title, image: image, children: children.map(makeElement))
        case .section(let children):
            return UIMenu(title: item.title, options: .displayInline, children: children.map(makeElement))
        }
    }
}
#endif

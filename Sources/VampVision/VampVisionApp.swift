import SwiftUI

@main
struct VampVisionApp: App {
    @StateObject private var store = VampVisionSessionStore()

    var body: some Scene {
        WindowGroup("Vamp Vision", id: "hub") {
            VampVisionHubView()
                .environmentObject(store)
        }
        .defaultSize(width: 820, height: 640)

        WindowGroup(for: VampVisionWindowTarget.self) { $target in
            VampVisionSpatialWindowView(target: target)
                .environmentObject(store)
        }
        .defaultSize(width: 1200, height: 780)
    }
}

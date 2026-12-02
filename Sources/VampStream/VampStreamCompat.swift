import Combine
import SwiftUI

// `onChangeCompat` normally lives in ClientiOSApp.swift, which this target excludes (Vamp Stream
// has its own @main). Several shared ClientiOS views depend on it, so provide the same helper
// here — scoped to the Vamp Stream module, so there is no duplicate with Vamp Control.
extension View {
    @ViewBuilder
    func onChangeCompat<Value: Equatable>(
        of value: Value,
        perform action: @escaping (Value) -> Void
    ) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            onChange(of: value, perform: action)
        }
    }
}

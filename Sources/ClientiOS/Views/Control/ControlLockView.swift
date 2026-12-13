import SwiftUI

struct ControlLockView: View {
    @ObservedObject var lockService: AppLockService

    private var biometrySymbol: String {
        switch lockService.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock.open"
        }
    }

    private var unlockTitle: LocalizedStringKey {
        if lockService.isAuthenticating { return "Unlocking…" }
        switch lockService.biometryType {
        case .faceID: return "Unlock with Face ID"
        case .touchID: return "Unlock with Touch ID"
        case .opticID: return "Unlock with Optic ID"
        default: return "Unlock Control"
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: ControlDesign.section) {
                    ControlWordmark().padding(.top, ControlDesign.gutter)
                    Spacer(minLength: ControlDesign.stack)
                    Image(systemName: lockService.biometryType == .none ? "lock.shield" : biometrySymbol)
                        .font(.system(size: 56, weight: .ultraLight)).foregroundStyle(ControlDesign.accent)
                        .accessibilityHidden(true)
                    VStack(spacing: ControlDesign.gap) {
                        Text("Just for you.").font(.largeTitle.weight(.bold))
                        Text("Unlock Control to return to your Mac.")
                            .font(.subheadline).foregroundStyle(ControlDesign.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    if let error = lockService.authError {
                        Text(error).font(.subheadline).foregroundStyle(ControlDesign.accent)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ControlPrimaryButton(title: unlockTitle,
                                         symbol: biometrySymbol, isDisabled: lockService.isAuthenticating) {
                        Task { await lockService.authenticate() }
                    }.frame(maxWidth: 320)
                    Spacer(minLength: ControlDesign.stack)
                    ControlPrivacyFootnote().padding(.bottom, ControlDesign.section)
                }
                .foregroundStyle(ControlDesign.ink)
                .padding(.horizontal, ControlDesign.gutter)
                .frame(maxWidth: ControlDesign.readableWidth)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background { ControlBackground() }
        .task { await lockService.authenticate() }
    }
}

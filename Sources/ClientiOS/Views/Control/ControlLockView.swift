import SwiftUI

struct ControlLockView: View {
    @ObservedObject var lockService: AppLockService
    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: ControlDesign.section) {
                    ControlWordmark().padding(.top, ControlDesign.gutter)
                    Spacer(minLength: ControlDesign.stack)
                    Image(systemName: "lock.shield")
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
                    ControlPrimaryButton(title: lockService.isAuthenticating ? "Unlocking…" : "Unlock Control",
                                         symbol: "lock.open", isDisabled: lockService.isAuthenticating) {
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

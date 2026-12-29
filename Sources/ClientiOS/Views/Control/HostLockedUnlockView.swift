import SwiftUI
import SharedModels

/// Shown over a session while its Mac is locked or at the login window.
/// Supports Paper theme contrast, biometric Keychain unlock keyed strictly by stable host ID,
/// re-verification after Face ID awaits, and never auto-deletes saved Keychain passwords on timeout.
struct HostLockedUnlockView: View {
    @ObservedObject var sessionCoordinator: ClientSessionCoordinator
    let isViewOnly: Bool
    let topSafeInset: CGFloat
    let bottomSafeInset: CGFloat
    let onLeave: () -> Void

    @Environment(\.isPaper) private var isPaper
    @State private var passwordText = ""
    @State private var isSubmitting = false
    @State private var didNotTake = false
    @State private var rememberPassword = true
    @State private var authError: String?
    @State private var showsManualField = false
    @State private var confirmsForget = false
    @State private var didAutoPrompt = false
    @State private var hasSavedPassword = false
    @State private var watchdogTask: Task<Void, Never>?

    /// Stable host identity only — never falls back to mutable display name.
    private var unlockHostKey: String? {
        if let fp = sessionCoordinator.connectedHostFingerprint, !fp.isEmpty {
            return "sync:\(fp)"
        }
        if let id = sessionCoordinator.lastEndpoint?.id {
            return "sync:\(id.uuidString)"
        }
        return nil
    }

    @FocusState private var isTyping: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checks = 0

    private var canUnlock: Bool { sessionCoordinator.canOfferRemoteUnlock && !isViewOnly }
    private var canUseBiometry: Bool { MacUnlockCredentialStore.canAuthenticateDeviceOwner }
    private var macName: String { sessionCoordinator.connectedHostName ?? String(localized: "Your Mac") }

    var body: some View {
        GeometryReader { proxy in
            let isSideways = proxy.size.width > proxy.size.height
            let layout = isSideways ? AnyLayout(HStackLayout(spacing: 40)) : AnyLayout(VStackLayout(spacing: 34))
            ScrollView(showsIndicators: false) {
                // Upright, what you tap stands by your thumb.
                let isApart = canUnlock && !isSideways
                layout {
                    if isApart { Spacer(minLength: 0) }
                    // Typing leaves room for the keyboard.
                    mac(height: isTyping || isSideways ? 120 : 236)
                    if isApart { Spacer(minLength: 0) }
                    controls.frame(maxWidth: 340)
                }
                .padding(.horizontal, ControlDesign.section)
                // The bar on top, and as much below where the Mac stands in the middle.
                .padding(.top, 64)
                .padding(.bottom, isApart ? ControlDesign.gutter : 64)
                .padding(.top, max(topSafeInset - proxy.safeAreaInsets.top, 0))
                .padding(.bottom, max(bottomSafeInset - proxy.safeAreaInsets.bottom, 0))
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment: .top) {
                bar.padding(.top, max(topSafeInset - proxy.safeAreaInsets.top, 0) + 8)
                    .padding(.horizontal, ControlDesign.gutter)
            }
        }
        .background { ground.ignoresSafeArea() }
        .controlAnimation(.smooth(duration: 0.35), value: isTyping)
        .controlAnimation(.smooth(duration: 0.35), value: showsManualField)
        .fontDesign(nil)
        .confirmationDialog("Forget the saved password?", isPresented: $confirmsForget, titleVisibility: .visible) {
            Button("Forget Password", role: .destructive) {
                if let key = unlockHostKey {
                    MacUnlockCredentialStore.deletePassword(for: key)
                }
                hasSavedPassword = false
                showsManualField = true
                authError = nil
            }
        } message: {
            Text("You’ll type your Mac password to unlock \(macName) next time.")
        }
        .task(id: unlockHostKey) {
            refreshSavedState()
            if canUnlock,
               hasSavedPassword,
               !showsManualField,
               !didAutoPrompt,
               MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                didAutoPrompt = true
                await submitBiometricUnlock()
            }
        }
        .onChange(of: sessionCoordinator.activeSessionID) { _, _ in
            resetUnlockState()
        }
        .onChange(of: sessionCoordinator.hostLockState) { _, newState in
            if newState == .unlockedActiveSession {
                resetUnlockState()
            }
        }
        .onChange(of: sessionCoordinator.canOfferRemoteUnlock) { _, allowed in
            guard allowed, !isViewOnly else { return }
            refreshSavedState()
            if hasSavedPassword,
               !showsManualField,
               !didAutoPrompt,
               MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                didAutoPrompt = true
                Task { await submitBiometricUnlock() }
            }
        }
        .onDisappear {
            watchdogTask?.cancel()
            watchdogTask = nil
            passwordText = ""
            didAutoPrompt = false
        }
    }

    /// Solid, so nothing of the locked Mac's last picture shows, with a little light where the Mac stands.
    private var ground: some View {
        ZStack {
            ControlDesign.chromeInverse
            if !isPaper {
                RadialGradient(colors: [.white.opacity(isSubmitting ? 0.16 : 0.09), .clear],
                               center: UnitPoint(x: 0.5, y: 0.36), startRadius: 0, endRadius: 320)
            }
        }
        .controlAnimation(.smooth(duration: 0.9), value: isSubmitting)
    }

    private var bar: some View {
        HStack {
            barButton("Back to Macs", symbol: "chevron.backward", action: onLeave)
            Spacer()
            barButton("Refresh", symbol: "arrow.clockwise") {
                checks += 1
                sessionCoordinator.sendConnectionProbe()
            }
        }
    }

    private func barButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                .symbolEffect(.bounce, value: symbol == "arrow.clockwise" && !reduceMotion ? checks : 0)
                .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                .controlButtonGlass()
                .contentShape(Circle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(title)
    }

    /// The Mac itself, dimmed while it is locked and lit as it opens.
    private func mac(height: CGFloat) -> some View {
        VStack(spacing: 4) {
            Group {
                if isPaper {
                    let shape = ControlMacShape(name: macName)
                    ControlMacOutline(shape: shape, k: (height - 24) / 47.8, screen: .hatched) { EmptyView() }
                        .frame(height: height, alignment: .bottom)
                } else {
                    ControlNightPortrait(
                        mac: ControlDesk.Mac(id: "locked", name: macName, source: "sync", route: "", status: .online, open: {}),
                        size: CGSize(width: height * 1.09, height: height))
                        .colorMultiply(Color(white: isSubmitting ? 1 : 0.42))
                        .controlAnimation(.smooth(duration: 0.9), value: isSubmitting)
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: macName).font(.title2.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                .lineLimit(2).multilineTextAlignment(.center)
            Label(isSubmitting ? "Unlocking…" : "Locked", systemImage: isSubmitting ? "lock.open.fill" : "lock.fill")
                .font(.subheadline).foregroundStyle(ControlDesign.secondary)
                .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var controls: some View {
        let biometry = MacUnlockCredentialStore.currentBiometry
        VStack(spacing: ControlDesign.inset) {
            if !canUnlock {
                Text(isViewOnly
                     ? "Unlock it on the Mac. Your session picks up again by itself."
                     : "Unlock it on the Mac, or turn on Remote Unlock in Vamp Sync there. Your session picks up again by itself.")
                    .font(.subheadline).foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 290)
            } else if hasSavedPassword, !showsManualField, canUseBiometry {
                ControlPrimaryButton(title: "Unlock with \(biometry.displayName)", symbol: biometry.symbolName, isDisabled: isSubmitting) {
                    Task { await submitBiometricUnlock() }
                }
                problem("The Mac is still locked. Your saved password may have changed or the Mac took longer to respond.")
                HStack(spacing: ControlDesign.section) {
                    textButton("Enter Password") { authError = nil; didNotTake = false; showsManualField = true; isTyping = true }
                    textButton("Forget Saved") { confirmsForget = true }
                }
            } else {
                passwordField
                problem("The Mac is still locked. Check the password and try again.")
                if canUseBiometry, unlockHostKey != nil {
                    Toggle(isOn: $rememberPassword) {
                        Text("Use \(biometry.displayName) next time").font(.subheadline).foregroundStyle(ControlDesign.ink)
                    }
                    .tint(ControlDesign.available)
                    .padding(.horizontal, ControlDesign.inset)
                }
                if hasSavedPassword, canUseBiometry {
                    textButton("Use \(biometry.displayName) instead") {
                        showsManualField = false
                        Task { await submitBiometricUnlock() }
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
    }

    /// Like the Mac's own login window: the password and an arrow.
    private var passwordField: some View {
        HStack(spacing: 0) {
            SecureField("", text: $passwordText, prompt: Text("Mac login password").foregroundStyle(ControlDesign.secondary))
                .font(.body).foregroundStyle(ControlDesign.ink).tint(ControlDesign.ink)
                .multilineTextAlignment(.leading)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .privacySensitive()
                .focused($isTyping)
                .onSubmit { Task { await submitUnlock() } }
                .padding(.leading, 20)
            Button { Task { await submitUnlock() } } label: {
                Group {
                    if isSubmitting { ProgressView() } else { Image(systemName: "arrow.right").font(.body.weight(.semibold)) }
                }
                .foregroundStyle(ControlDesign.ink)
                .frame(width: 40, height: 40)
                .background(ControlDesign.ink.opacity(passwordText.isEmpty ? 0.06 : 0.18), in: Circle())
                .frame(width: 52, height: 52)
                .contentShape(Circle())
            }
            .buttonStyle(ControlPressStyle())
            .disabled(passwordText.isEmpty || isSubmitting)
            .accessibilityLabel("Unlock Mac")
        }
        .frame(height: 52)
        .controlButtonGlass()
    }

    @ViewBuilder private func problem(_ stillLocked: LocalizedStringKey) -> some View {
        if let authError {
            Text(authError).font(.footnote).foregroundStyle(ControlDesign.caution)
        } else if didNotTake, !isSubmitting {
            Text(stillLocked).font(.footnote).foregroundStyle(ControlDesign.caution)
        }
    }

    private func textButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(ControlDesign.ink.opacity(0.8))
                .frame(minHeight: ControlDesign.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
    }

    private func refreshSavedState() {
        if let key = unlockHostKey {
            hasSavedPassword = MacUnlockCredentialStore.hasSavedPassword(for: key)
        } else {
            hasSavedPassword = false
        }
    }

    private func resetUnlockState() {
        watchdogTask?.cancel()
        watchdogTask = nil
        passwordText = ""
        isSubmitting = false
        didNotTake = false
        authError = nil
        showsManualField = false
        didAutoPrompt = false
    }

    private func scheduleReenableWatchdog() {
        watchdogTask?.cancel()
        let submittedSession = sessionCoordinator.activeSessionID
        watchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled,
                  sessionCoordinator.activeSessionID == submittedSession else { return }
            isSubmitting = false
            didNotTake = sessionCoordinator.hostLockState == .lockedOrLoginWindow
        }
    }

    @MainActor
    private func submitBiometricUnlock() async {
        guard sessionCoordinator.canOfferRemoteUnlock,
              !isViewOnly,
              let key = unlockHostKey,
              !isSubmitting else { return }
        let expectedSession = sessionCoordinator.activeSessionID
        authError = nil
        didNotTake = false
        do {
            let password = try await MacUnlockCredentialStore.authenticateAndLoadPassword(
                for: key,
                macName: sessionCoordinator.connectedHostName ?? "your Mac"
            )
            // Re-verify session, host key, and lock state after the async Face ID prompt.
            guard sessionCoordinator.activeSessionID == expectedSession,
                  unlockHostKey == key,
                  sessionCoordinator.hostLockState == .lockedOrLoginWindow else { return }
            AppHaptics.selection()
            isSubmitting = true
            sessionCoordinator.sendUnlockPassword(password)
            scheduleReenableWatchdog()
        } catch MacUnlockCredentialStore.AuthError.cancelled {
            // User dismissed Face ID — leave button ready.
        } catch {
            authError = error.localizedDescription
        }
    }

    @MainActor
    private func submitUnlock() async {
        guard sessionCoordinator.canOfferRemoteUnlock,
              !isViewOnly,
              !passwordText.isEmpty,
              !isSubmitting else { return }
        didNotTake = false
        authError = nil
        let password = passwordText
        let shouldSave = rememberPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner
        let hostKey = unlockHostKey
        let expectedSession = sessionCoordinator.activeSessionID
        let biometry = MacUnlockCredentialStore.currentBiometry
        let macName = sessionCoordinator.connectedHostName ?? "your Mac"

        if shouldSave, let hostKey {
            do {
                try await MacUnlockCredentialStore.authenticateDeviceOwner(
                    reason: "Save password for \(biometry.displayName) Unlock on \(macName)"
                )
                guard sessionCoordinator.activeSessionID == expectedSession,
                      unlockHostKey == hostKey,
                      sessionCoordinator.hostLockState == .lockedOrLoginWindow else { return }
                let saved = MacUnlockCredentialStore.savePassword(password, for: hostKey)
                hasSavedPassword = saved
            } catch MacUnlockCredentialStore.AuthError.cancelled {
                return
            } catch {
                authError = error.localizedDescription
                return
            }
        }

        isSubmitting = true
        passwordText = ""
        sessionCoordinator.sendUnlockPassword(password)
        // Never auto-delete saved Keychain passwords on timeout — slow networks or hosts must
        // not wipe valid user credentials.
        scheduleReenableWatchdog()
    }
}

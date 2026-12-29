import SwiftUI
import SharedModels

/// Locked-Mac / login-window overlay used by `MirrorScreen`.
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

    private var surfaceFill: Color {
        isPaper ? ControlPaper.sheet : Color(red: 0.11, green: 0.115, blue: 0.13).opacity(0.94)
    }

    private var primaryInk: Color {
        isPaper ? ControlPaper.ink : .white
    }

    private var secondaryInk: Color {
        isPaper ? ControlPaper.ink.opacity(0.68) : Color.white.opacity(0.72)
    }

    private var mutedInk: Color {
        isPaper ? ControlPaper.ink.opacity(0.5) : Color.white.opacity(0.5)
    }

    private var pillFill: Color {
        isPaper ? ControlPaper.ink.opacity(0.06) : Color.white.opacity(0.09)
    }

    private var borderStroke: Color {
        isPaper ? ControlPaper.ink.opacity(0.28) : Color.white.opacity(0.14)
    }

    var body: some View {
        let canUnlock = sessionCoordinator.canOfferRemoteUnlock && !isViewOnly
        let biometry = MacUnlockCredentialStore.currentBiometry
        let macName = sessionCoordinator.connectedHostName ?? "Your Mac"
        let showBiometricCard = canUnlock
            && hasSavedPassword
            && !showsManualField
            && MacUnlockCredentialStore.canAuthenticateDeviceOwner

        ZStack {
            ControlDesign.chromeGround(isPaper ? 0.94 : 0.84).ignoresSafeArea()
            if !isPaper {
                RadialGradient(
                    colors: [ControlDesign.primary.opacity(0.16), .clear],
                    center: .top,
                    startRadius: 20,
                    endRadius: 340
                )
                .ignoresSafeArea()
            }

            GeometryReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        Spacer(minLength: max(topSafeInset, proxy.safeAreaInsets.top, 20) + 16)

                        VStack(spacing: 18) {
                            ZStack {
                                Circle()
                                    .fill(ControlDesign.primary.opacity(isPaper ? 0.12 : 0.18))
                                    .frame(width: 60, height: 60)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(ControlDesign.primary.opacity(isPaper ? 0.55 : 0.38), lineWidth: 1)
                                    }
                                Image(systemName: showBiometricCard ? biometry.symbolName : "lock.fill")
                                    .font(.system(size: 26, weight: .medium))
                                    .foregroundStyle(ControlDesign.primary)
                            }
                            .accessibilityHidden(true)

                            VStack(spacing: 8) {
                                Text("Unlock your Mac")
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(primaryInk)

                                HStack(spacing: 6) {
                                    Image(systemName: "laptopcomputer")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(ControlDesign.primary)
                                    Text(macName)
                                        .font(.caption.weight(.semibold).monospaced())
                                        .foregroundStyle(primaryInk.opacity(0.9))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(pillFill, in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(borderStroke, lineWidth: isPaper ? 1 : 0.6)
                                }
                            }

                            if !canUnlock {
                                Text(isViewOnly
                                     ? "Unlock your Mac directly to resume this session."
                                     : "Unlock your Mac directly, or enable Remote Unlock in Vamp Sync settings on your Mac.")
                                    .font(.subheadline)
                                    .foregroundStyle(secondaryInk)
                                    .multilineTextAlignment(.center)
                            } else if showBiometricCard {
                                Text("Authenticate with \(biometry.displayName) to unlock \(macName).")
                                    .font(.subheadline)
                                    .foregroundStyle(secondaryInk)
                                    .multilineTextAlignment(.center)

                                ControlPrimaryButton(
                                    title: isSubmitting ? "Unlocking…" : "Unlock with \(biometry.displayName)",
                                    symbol: biometry.symbolName,
                                    isDisabled: isSubmitting,
                                    fillsWidth: true
                                ) {
                                    Task { await submitBiometricUnlock() }
                                }

                                if let authError {
                                    Text(authError)
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }
                                if didNotTake && !isSubmitting {
                                    Text("The Mac is still locked. Your saved password may have changed or the Mac took longer to respond.")
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }

                                HStack(spacing: 20) {
                                    Button("Enter Password") {
                                        AppHaptics.selection()
                                        authError = nil
                                        showsManualField = true
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(primaryInk.opacity(0.88))
                                    .frame(minHeight: ControlDesign.minTouchTarget)

                                    Button("Forget Saved") {
                                        AppHaptics.selection()
                                        confirmsForget = true
                                    }
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(mutedInk)
                                    .frame(minHeight: ControlDesign.minTouchTarget)
                                }
                            } else {
                                Text("Enter your Mac login password to unlock remotely.")
                                    .font(.subheadline)
                                    .foregroundStyle(secondaryInk)
                                    .multilineTextAlignment(.center)

                                HStack(spacing: 10) {
                                    Image(systemName: "key.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(mutedInk)
                                    SecureField(
                                        "",
                                        text: $passwordText,
                                        prompt: Text("Mac login password").foregroundStyle(mutedInk)
                                    )
                                    .font(.body)
                                    .textContentType(.password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.go)
                                    .privacySensitive()
                                    .foregroundStyle(primaryInk)
                                    .tint(ControlDesign.primary)
                                    .onSubmit { Task { await submitUnlock() } }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(isPaper ? Color.white : pillFill, in: RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                                        .strokeBorder(borderStroke, lineWidth: isPaper ? 1.0 : 0.75)
                                }

                                if MacUnlockCredentialStore.canAuthenticateDeviceOwner, unlockHostKey != nil {
                                    Toggle(isOn: $rememberPassword) {
                                        HStack(spacing: 8) {
                                            Image(systemName: biometry.symbolName)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(rememberPassword ? ControlDesign.primary : mutedInk)
                                            Text("Save for \(biometry.displayName) Unlock")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(primaryInk.opacity(0.9))
                                        }
                                    }
                                    .toggleStyle(.switch)
                                    .tint(ControlDesign.primary)
                                }

                                if let authError {
                                    Text(authError)
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }
                                if didNotTake && !isSubmitting {
                                    Text("The Mac is still locked. Check the password and try again.")
                                        .font(.footnote)
                                        .foregroundStyle(ControlDesign.caution)
                                        .multilineTextAlignment(.center)
                                }

                                ControlPrimaryButton(
                                    title: isSubmitting
                                        ? "Unlocking…"
                                        : (rememberPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner && unlockHostKey != nil
                                           ? "Unlock & Save \(biometry.displayName)"
                                           : "Unlock Mac"),
                                    symbol: rememberPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner && unlockHostKey != nil
                                        ? biometry.symbolName
                                        : "lock.open.fill",
                                    isDisabled: passwordText.isEmpty || isSubmitting,
                                    fillsWidth: true
                                ) {
                                    Task { await submitUnlock() }
                                }

                                if hasSavedPassword && MacUnlockCredentialStore.canAuthenticateDeviceOwner {
                                    Button {
                                        AppHaptics.selection()
                                        showsManualField = false
                                        Task { await submitBiometricUnlock() }
                                    } label: {
                                        Label("Use \(biometry.displayName) instead", systemImage: biometry.symbolName)
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(primaryInk.opacity(0.88))
                                    }
                                    .frame(minHeight: ControlDesign.minTouchTarget)
                                }
                            }

                            Divider().overlay(borderStroke)

                            HStack(spacing: 10) {
                                Button {
                                    AppHaptics.selection()
                                    sessionCoordinator.sendConnectionProbe()
                                } label: {
                                    Label("Refresh", systemImage: "arrow.clockwise")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(primaryInk.opacity(0.9))
                                        .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                                        .background(pillFill, in: Capsule())
                                        .overlay { Capsule().strokeBorder(borderStroke, lineWidth: isPaper ? 1 : 0.6) }
                                }
                                .buttonStyle(ControlPressStyle())

                                Button {
                                    AppHaptics.selection()
                                    onLeave()
                                } label: {
                                    Text("Back to Macs")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(secondaryInk)
                                        .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                                        .background(isPaper ? Color.white : pillFill.opacity(0.7), in: Capsule())
                                        .overlay { Capsule().strokeBorder(borderStroke, lineWidth: isPaper ? 1 : 0.6) }
                                }
                                .buttonStyle(ControlPressStyle())
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: 344)
                        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 26, style: .continuous)
                                .strokeBorder(isPaper ? ControlPaper.ink : borderStroke, lineWidth: isPaper ? 1.2 : 0.8)
                        }
                        .shadow(color: .black.opacity(isPaper ? 0.12 : 0.5), radius: isPaper ? 18 : 32, y: isPaper ? 8 : 16)
                        .padding(.horizontal, 20)

                        Spacer(minLength: max(bottomSafeInset, proxy.safeAreaInsets.bottom, 24) + 16)
                    }
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .fontDesign(.default)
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

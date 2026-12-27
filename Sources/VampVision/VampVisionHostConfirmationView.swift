import SwiftUI

/// First-contact pairing sheet. The user compares the fetched (verified-not-yet-trusted)
/// fingerprint with the one Vamp Sync shows on the Mac before anything is sealed/saved.
struct VampVisionHostConfirmationView: View {
    @EnvironmentObject private var store: VampVisionSessionStore
    let confirmation: VampVisionPendingHostConfirmation

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(
                confirmation.isLegacyHost ? "Connect Without Verification?" : "Confirm This Mac's Identity",
                systemImage: confirmation.isLegacyHost ? "exclamationmark.triangle.fill" : "checkmark.shield.fill"
            )
            .font(.title2.weight(.semibold))
            .foregroundStyle(confirmation.isLegacyHost ? .orange : .primary)

            if confirmation.fingerprint != nil {
                Text("Compare this fingerprint with the one shown in Vamp Sync on \(confirmation.hostName).")
                Text(confirmation.groupedFingerprint)
                    .font(.system(.title3, design: .monospaced))
                    .multilineTextAlignment(.leading)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text("Only continue if the fingerprints match exactly. This identity is saved and checked on every future connection.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(confirmation.hostName) is running a version of Vamp Sync without the signed key exchange, so this client cannot verify its identity.")
                    .foregroundStyle(.secondary)
                Text("Continue only if you trust this Mac on your network. Updating Vamp Sync on that Mac enables verified pairing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    store.cancelPendingHostConfirmation()
                }
                Button(confirmation.isLegacyHost ? "Connect Anyway" : "Trust & Connect") {
                    store.confirmPendingHost()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(28)
        .frame(minWidth: 520, maxWidth: 640)
    }
}

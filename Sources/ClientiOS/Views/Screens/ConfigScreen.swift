import SwiftUI

// MARK: - Vamp Sync promo + explainer
//
// Shared card used by the historical Vamp Terminal guide/home views.

enum VampHostLinks {
    static let direct = URL(string: "https://thevamp.app/sync/#editions")!
}

/// A cross-promo–style card for installing Vamp Sync.
struct VampHostPromoCard: View {
    struct Badge: Identifiable {
        let id = UUID()
        let icon: String
        let label: String
    }

    let eyebrow: String
    let title: String
    let subtitle: String
    let badges: [Badge]
    let ctaLabel: String
    let ctaIcon: String
    let url: URL

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                iconTile
                VStack(alignment: .leading, spacing: 3) {
                    Text(eyebrow)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .tracking(1.5)
                        .foregroundColor(PR.dim)
                    Text(title)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(PR.fg)
                    Text(subtitle)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(PR.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if !badges.isEmpty {
                HStack(spacing: 8) {
                    ForEach(badges) { badge in
                        HStack(spacing: 5) {
                            Image(systemName: badge.icon)
                                .font(.system(size: 9, weight: .semibold))
                            Text(badge.label)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .foregroundColor(PR.fg2)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .overlay(Capsule().strokeBorder(PR.border, lineWidth: 1))
                    }
                    Spacer(minLength: 0)
                }
            }

            Button {
                openURL(url)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: ctaIcon)
                        .font(.system(size: 12, weight: .semibold))
                    Text(ctaLabel)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(PR.bg)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(PR.accent)
                .clipShape(RoundedRectangle(cornerRadius: PR.r8))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .prGlassSurface(in: RoundedRectangle(cornerRadius: PR.rCard, style: .continuous))
    }

    private var iconTile: some View {
        Image("VampHostIcon")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    static var direct: VampHostPromoCard {
        VampHostPromoCard(
            eyebrow: "DIRECT DOWNLOAD",
            title: "Vamp Sync",
            subtitle: "The open-source Mac desktop and app-window host distributed directly by the project.",
            badges: [Badge(icon: "bolt.fill", label: "website edition"), Badge(icon: "chevron.left.forwardslash.chevron.right", label: "open source")],
            ctaLabel: "Download",
            ctaIcon: "arrow.down.circle.fill",
            url: VampHostLinks.direct
        )
    }
}

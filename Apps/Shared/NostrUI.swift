import PeelCore
import PeelUI
import SwiftUI

/// Nostr brand colour and shared SwiftUI components used on both Mac and iPhone.
enum NostrBrand {
    /// Nostr Violet (#8B5CF6).
    static let purple = Color(red: 139.0 / 255.0, green: 92.0 / 255.0, blue: 246.0 / 255.0)
}

/// Nostr's purple emblem, drawn as a vector shape so it stays crisp at every
/// size (chat-list badges, message pills, composer pill, and Connections › Nostr).
struct NostrLogo: View {
    var size: CGFloat = 16

    var body: some View {
        ZStack {
            Circle()
                .fill(NostrBrand.purple)
            Circle()
                .strokeBorder(.white.opacity(0.28), lineWidth: max(0.8, size * 0.06))
                .padding(size * 0.1)
            Image(systemName: "bird.fill")
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Nostr")
    }
}

/// Compact per-message indicator shown on every Nostr message (received or
/// sent), making Nostr origin and delivery unmistakable inside merged chats.
struct NostrMessageBadge: View {
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            NostrLogo(size: compact ? 11 : 12)
            if !compact {
                Text("Nostr")
                    .font(Theme.font(10, .semibold))
                    .foregroundStyle(NostrBrand.purple)
            }
        }
        .padding(.horizontal, compact ? 3 : 5)
        .padding(.vertical, 1.5)
        .background(NostrBrand.purple.opacity(0.12), in: Capsule())
        .accessibilityLabel("Via Nostr")
    }
}

/// Renders NIP-30 custom emojis attached to a Nostr message (e.g. `:shortcode:`
/// with its HTTPS image URL).
struct NostrCustomEmojiBar: View {
    let emojis: [NostrCustomEmoji]

    var body: some View {
        if !emojis.isEmpty {
            HStack(spacing: 6) {
                ForEach(emojis, id: \.shortcode) { emoji in
                    HStack(spacing: 4) {
                        if let urlString = emoji.url.httpsOnly, let url = URL(string: urlString) {
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .success(let image):
                                    image
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 24, height: 24)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                default:
                                    Text(":\(emoji.shortcode):")
                                        .font(Theme.font(11, .medium))
                                        .foregroundStyle(NostrBrand.purple)
                                }
                            }
                        } else {
                            Text(":\(emoji.shortcode):")
                                .font(Theme.font(11, .medium))
                                .foregroundStyle(NostrBrand.purple)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(NostrBrand.purple.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityLabel("Custom emoji \(emoji.shortcode)")
                }
            }
            .padding(.top, 2)
        }
    }
}

import PeelCore
import PeelUI
import SwiftUI

/// Signal brand colour and shared SwiftUI components used on both Mac and iPhone.
enum SignalBrand {
    /// Signal Ultramarine (#3A76F0).
    static let blue = Color(red: 58.0 / 255.0, green: 118.0 / 255.0, blue: 240.0 / 255.0)
}

extension DefaultTransport {
    var displayName: String {
        switch self {
        case .sphinx: return String(localized: "Peel")
        case .signal: return String(localized: "Signal")
        case .nostr: return String(localized: "Nostr")
        case .lastUsed: return String(localized: "Reply via last app")
        }
    }
}

/// Signal's blue speech-bubble mark with dashed outer ring, drawn as a vector
/// shape so it stays crisp at every size (chat-list badges, message pills, and
/// Connections › Signal).
struct SignalLogo: View {
    var size: CGFloat = 16

    var body: some View {
        ZStack {
            Circle()
                .fill(SignalBrand.blue)
            Circle()
                .strokeBorder(
                    .white.opacity(0.85),
                    style: StrokeStyle(
                        lineWidth: max(1, size * 0.08),
                        lineCap: .round,
                        dash: [max(1.5, size * 0.16), max(1.5, size * 0.14)]
                    )
                )
                .padding(size * 0.14)
            Image(systemName: "bubble.left.fill")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Signal")
    }
}

/// Compact per-message indicator shown on every Signal message (received or
/// sent), making Signal origin and delivery unmistakable inside merged chats.
struct SignalMessageBadge: View {
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            SignalLogo(size: compact ? 11 : 12)
            if !compact {
                Text("Signal")
                    .font(Theme.font(10, .semibold))
                    .foregroundStyle(SignalBrand.blue)
            }
        }
        .padding(.horizontal, compact ? 3 : 5)
        .padding(.vertical, 1.5)
        .background(SignalBrand.blue.opacity(0.12), in: Capsule())
        .accessibilityLabel("Via Signal")
    }
}

/// Renders Signal emoji reactions grouped by emoji with counts; tapping toggles
/// the current user's reaction on that message.
struct SignalReactionsBar: View {
    @Environment(AppModel.self) private var model
    let message: Message

    private struct Group: Identifiable {
        let emoji: String
        let count: Int
        let includesMe: Bool
        var id: String { emoji }
    }

    private var accentColor: Color {
        message.isNostr ? NostrBrand.purple : SignalBrand.blue
    }

    private var groups: [Group] {
        let myIds: Set<String>
        if let protocolID = MessagingProtocolID(transport: message.messageTransport) {
            myIds = model.transports.ownIDs(for: protocolID)
        } else {
            myIds = ["me"]
        }
        var order: [String] = []
        var counts: [String: (count: Int, mine: Bool)] = [:]
        for r in message.signalReactions {
            if counts[r.emoji] == nil { order.append(r.emoji) }
            let prev = counts[r.emoji] ?? (0, false)
            counts[r.emoji] = (prev.count + 1, prev.mine || myIds.contains(r.sender))
        }
        return order.map { emoji in
            let entry = counts[emoji] ?? (0, false)
            return Group(emoji: emoji, count: entry.count, includesMe: entry.mine)
        }
    }

    var body: some View {
        let items = groups
        if !items.isEmpty {
            HStack(spacing: 4) {
                ForEach(items) { item in
                    Button {
                        Task {
                            await model.sendProtocolReaction(
                                emoji: item.emoji,
                                to: message,
                                remove: message.isSignal && item.includesMe
                            )
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(item.emoji)
                                .font(.system(size: 13))
                            if item.count > 1 {
                                Text("\(item.count)")
                                    .font(Theme.font(11, .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(item.includesMe ? accentColor : Theme.secondaryText)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (item.includesMe ? accentColor.opacity(0.16) : Theme.hover.opacity(0.7)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(item.emoji), \(item.count)")
                }
            }
            .padding(.top, 2)
        }
    }
}

/// Renders a Signal sticker message tile.
struct SignalStickerCard: View {
    let sticker: SignalSticker

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "face.smiling")
                .font(.system(size: 24))
                .foregroundStyle(SignalBrand.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Signal Sticker")
                    .font(Theme.font(13, .medium))
                    .foregroundStyle(Theme.text)
                Text("#\(sticker.stickerId)")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.secondaryText)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.hover.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityLabel("Signal sticker #\(sticker.stickerId)")
    }
}

/// Composer pill showing the active send transport (`Peel`, `Nostr`, or `Signal`).
/// For merged contacts, lets the user override the transport for this message
/// (toggle for 2 linked apps, menu for 3 linked apps); for Signal-only or
/// Nostr-only chats, indicates delivery transport.
struct SignalTransportPill: View {
    @Environment(AppModel.self) private var model
    let chat: String
    let composer: ComposerID

    private var link: ContactLink? { model.contactLink(for: chat) }
    private var isMerged: Bool { link != nil }
    private var isSignalOnly: Bool { SignalChatID.isSignal(chat) && !isMerged }
    private var isNostrOnly: Bool { NostrChatID.isNostr(chat) && !isMerged }
    private var active: MessageTransport { model.activeTransport(for: chat, in: composer) }
    private var overridden: Bool { model.transports.composerOverrides[composer] != nil }

    private var activeColor: Color {
        switch active {
        case .sphinx: return Theme.accent
        case .signal: return SignalBrand.blue
        case .nostr: return NostrBrand.purple
        }
    }

    private func transportLabel(_ transport: MessageTransport) -> String {
        switch transport {
        case .sphinx: return String(localized: "Peel")
        case .signal: return String(localized: "Signal")
        case .nostr: return String(localized: "Nostr")
        }
    }

    var body: some View {
        if model.showsComposerTransportPill(for: chat) {
            if let link {
                let allowed = model.enabledProtocols.allowedTransports
                let transports = link.linkedTransports.filter { allowed.contains($0) }
                if transports.count > 2 {
                    Menu {
                        ForEach(transports, id: \.self) { transport in
                            Button {
                                model.transports.setComposerOverride(transport, for: composer)
                            } label: {
                                HStack {
                                    Text(transportLabel(transport))
                                    if transport == active {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        pillLabel(interactive: true)
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #endif
                    .fixedSize()
                    .help(String(localized: "Sending via \(transportLabel(active)) — choose another app for this message"))
                    .accessibilityLabel("Send via \(transportLabel(active))")
                    .accessibilityHint("Tap to pick transport for this message")
                } else if transports.count == 2 {
                    let next = transports.first(where: { $0 != active }) ?? active
                    Button {
                        model.transports.setComposerOverride(next, for: composer)
                    } label: {
                        pillLabel(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Sending via \(transportLabel(active)) — click to send this message via \(transportLabel(next)) instead"))
                    .accessibilityLabel("Send via \(transportLabel(active))")
                    .accessibilityHint("Tap to switch transport for this message")
                }
            } else if isSignalOnly || isNostrOnly {
                pillLabel(interactive: false)
                    .accessibilityLabel("Sending via \(transportLabel(active))")
            }
        }
    }

    private func pillLabel(interactive: Bool) -> some View {
        HStack(spacing: 4) {
            switch active {
            case .signal:
                SignalLogo(size: 13)
                Text("Signal")
                    .font(Theme.font(11, .semibold))
                    .foregroundStyle(SignalBrand.blue)
            case .nostr:
                NostrLogo(size: 13)
                Text("Nostr")
                    .font(Theme.font(11, .semibold))
                    .foregroundStyle(NostrBrand.purple)
            case .sphinx:
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text("Peel")
                    .font(Theme.font(11, .semibold))
                    .foregroundStyle(Theme.accent)
            }
            if interactive {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(activeColor.opacity(0.75))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            activeColor.opacity(overridden ? 0.20 : 0.12),
            in: Capsule()
        )
    }
}

/// Quick emoji reaction choices offered in Signal message menus on Mac & iPhone.
enum SignalQuickReactions {
    static let defaults = ["👍", "❤️", "😂", "😮", "😢", "🙏"]
}

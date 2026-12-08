import PeelCore
import PeelUI
import SwiftUI

/// A tribe link in a message (the Mac's `TribeLinkCard`): the tribe's image,
/// name, description and price when the account's own tribes host lists it
/// (its members only once joined), and Join through `JoinTribeSheet` (its
/// lookup, its price and its confirmation), or Open for a tribe this account
/// is in.
struct TribeLinkCard: View {
    @Environment(AppModel.self) private var model
    let link: TribeLink
    @State private var joining = false

    var body: some View {
        let known = model.tribes[link.pubkey]
        let read = model.linkedTribes[link]
        let info = read?.info
        let name = info?.name.trimmed.nilIfEmpty ?? known?.name?.trimmed.nilIfEmpty
        let member = TribeRoute.isMember(known)
        let deleted = read == .deleted || known?.status == .deleted
        let loading = read == nil || read == .loading
        PhoneCard {
            HStack(alignment: .top, spacing: Theme.Space.md) {
                icon(name: name, url: info?.img ?? known?.photoURL)
                    .frame(width: linkCardIconSize, height: linkCardIconSize)
                    .opacity(deleted ? 0.5 : 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name ?? (loading ? String(localized: "Loading tribe") : String(localized: "Tribe on \(link.host)")))
                        .phoneFont(.row.weight(.semibold))
                        .foregroundStyle(deleted ? Theme.secondaryText : Theme.text)
                        .lineLimit(1)
                        .redacted(reason: name == nil && loading ? .placeholder : [])
                    Text(detail(read, info: info, known: known, deleted: deleted) ?? " ")
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(2, reservesSpace: true)
                        .redacted(reason: name == nil && loading ? .placeholder : [])
                    HStack(spacing: Theme.Space.sm) {
                        facts(read, info: info, known: known, member: member, deleted: deleted)
                            .phoneFont(.time)
                            .monospacedDigit()
                            .foregroundStyle(Theme.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if member {
                            Button("Open") { model.openTribeLink(link.text) }
                                .buttonStyle(.peel(.outline, size: .touch))
                                .fixedSize()
                        } else if !deleted {
                            Button("Join") { joining = true }
                                .buttonStyle(.peel(.primary, size: .touch))
                                .fixedSize()
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.md)
        }
        .sheet(isPresented: $joining) {
            SheetStack { JoinTribeSheet(link: link.text, info: info) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tribe link: \(name ?? link.host)")
        .task(id: link) { await model.loadLinkedTribe(link) }
        .task(id: joined) {
            if joined { await model.loadKnownMembers(link.pubkey) }
        }
    }

    @ViewBuilder private func icon(name: String?, url: String?) -> some View {
        if let name {
            TribeIcon(name: name, url: url, pubkey: link.pubkey, size: linkCardIconSize)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: linkCardIconSize * 0.25, style: .continuous)
                    .fill(Theme.hover)
                Image(systemName: "person.3.fill")
                    .font(.system(size: linkCardIconSize * 0.36))
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(width: linkCardIconSize, height: linkCardIconSize)
        }
    }

    /// In the tribe, not only asking: its members are counted as in its
    /// details (`TribeMembers.countLabel`). Not otherwise: the registry's
    /// count is not kept up.
    private var joined: Bool {
        model.tribes[link.pubkey].map { !$0.left && $0.status == .active } ?? false
    }

    private func detail(_ read: LinkedTribe?, info: TribeInfo?, known: Tribe?, deleted: Bool) -> String? {
        if deleted { return String(localized: "This tribe has been deleted.") }
        if let problem = read?.problem { return problem }
        if let summary = (info?.summary ?? known?.summary)?.trimmed.nilIfEmpty { return summary }
        return read == nil || read == .loading ? String(localized: "Loading…") : link.host
    }

    @ViewBuilder private func facts(
        _ read: LinkedTribe?, info: TribeInfo?, known: Tribe?, member: Bool, deleted: Bool
    ) -> some View {
        let members = joined ? model.knownMembers[link.pubkey]?.countLabel : nil
        if deleted {
            EmptyView()
        } else if member {
            HStack(spacing: 5) {
                if known?.status == .pending {
                    Text("Asked to join")
                } else {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.confirmed)
                    Text("Joined")
                }
                if let members { Text("· \(members)") }
            }
        } else if let info {
            Text([info.isPrivate == true ? String(localized: "Private") : nil, String(localized: "\(info.joinPrice.text) to join")]
                .compactMap { $0 }.joined(separator: " · "))
        } else if read?.problem != nil {
            Button("Try again") { Task { await model.loadLinkedTribe(link, again: true) } }
                .buttonStyle(.peel(.link, size: .sm))
        } else if read == .elsewhere {
            Text(Formatting.shortKey(link.pubkey))
        }
    }
}

private let linkCardIconSize = Theme.AvatarSize.xl

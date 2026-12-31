import PeelCore
import PeelUI
import SwiftUI

/// You › Stadeum servers (`AppModel.boxes`): the Stadeum servers this account
/// is linked to, each as its member. A tap opens the server's own strut UI as
/// them, where its apps are (`Boxes.page(of:)`); a swipe or a long press
/// forgets it here. Always shown, with linking instructions when empty.
struct BoxesSection: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    /// The box whose page is being opened.
    @State private var opening: URL?

    var body: some View {
        let boxes = model.boxes
        Section {
            ForEach(boxes.links) { box in
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Button { open(box) } label: {
                        HStack {
                            // Its name, and its whole address under it: the one place a person reads that.
                            LabeledContent {
                                Text(box.person)
                            } label: {
                                Text(box.title)
                                Text(box.host)
                            }
                            if opening == box.url { ProgressView() }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(opening != nil)
                    .accessibilityHint("Opens \(box.title) as \(box.person)")
                    Toggle(BoxWords.syncPhotoLabel, isOn: Binding(
                        get: { box.syncPhoto },
                        set: { boxes.setSyncPhoto($0, for: box) }
                    ))
                    .phoneFont(.secondary)
                    if boxes.offersNotify(box) {
                        Toggle(BoxWords.notifyLabel, isOn: Binding(
                            get: { boxes.notifies(box) },
                            set: { boxes.setNotify($0, for: box) }
                        ))
                        .phoneFont(.secondary)
                        .disabled(boxes.isChangingNotify(box))
                    }
                }
                .swipeActions { Button("Forget", role: .destructive) { boxes.forget(box) } }
                .contextMenu { Button("Forget", systemImage: "trash", role: .destructive) { boxes.forget(box) } }
            }
            if let offer = boxes.linking {
                HStack(spacing: Theme.Space.sm) {
                    ProgressView()
                    Text("Linking Peel to \(offer.host)…")
                        .foregroundStyle(Theme.quietText(on: .raised))
                }
            }
            if boxes.links.isEmpty, boxes.linking == nil {
                Text(BoxWords.howToLink)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.quietText(on: .raised))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach([boxes.notice, boxes.problem].compactMap { $0 }, id: \.self) { line in
                Text(line)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            PhoneSectionHeader(String(localized: "Stadeum servers"))
        } footer: {
            if !boxes.links.isEmpty {
                Text(BoxWords.howToLink)
            }
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)
        // Which of them send notifications.
        .task { boxes.readApps() }
    }

    private func open(_ box: BoxLink) {
        opening = box.url
        Task {
            defer { opening = nil }
            if let page = await model.boxes.page(of: box) { router.orgPage = page }
        }
    }
}

/// Confirmation sheet for `peel://strut/link` on iOS (`Boxes.asking`):
/// asks whether to link Peel to the server, as whom, and whether to sync the
/// profile picture. Nothing is signed without tapping Link.
struct BoxLinkConfirmSheet: View {
    @Environment(AppModel.self) private var model
    let offer: BoxLinkOffer
    @State private var syncPhoto = true

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            SheetWords {
                Text(BoxWords.title(offer))
                    .font(Theme.font(20, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                LinkDetail(person: offer.challenge.person, caution: BoxWords.caution, size: 15)
                Toggle(BoxWords.syncPhotoLabel, isOn: $syncPhoto)
                    .font(Theme.font(15))
            }
            VStack(spacing: Theme.Space.sm) {
                Button {
                    model.boxes.accept(syncPhoto: syncPhoto)
                } label: {
                    Text("Link", tableName: "Shared").frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.primary, size: .touch))
                Button {
                    model.boxes.decline()
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.outline, size: .touch))
            }
        }
        .padding(24)
        .onChange(of: offer.id) { syncPhoto = true }
    }
}

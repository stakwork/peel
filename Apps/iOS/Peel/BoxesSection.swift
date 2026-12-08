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
                }
                .disabled(opening != nil)
                .accessibilityHint("Opens \(box.title) as \(box.person)")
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
    }

    private func open(_ box: BoxLink) {
        opening = box.url
        Task {
            defer { opening = nil }
            if let page = await model.boxes.page(of: box) { router.orgPage = page }
        }
    }
}

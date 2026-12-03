import PeelCore
import PeelUI
import SwiftUI
import UIKit

/// You › Stadeum (`AppModel.stadeum`, the model the Mac shares): Connect
/// Stadeum (a code to approve there), each workspace paired, Connect again
/// once Stadeum no longer knows this iPhone, and Disconnect. What it is
/// for: opening what the workspaces' assistants make, and their apps, here
/// (strut's specs/DESKTOP.md, "A device with no strut of its own").
struct StadeumSection: View {
    @Environment(AppModel.self) private var model
    @State private var refreshing = false

    var body: some View {
        let stadeum = model.stadeum
        Section {
            switch stadeum.status {
            case .off:
                Text("Open what your workspaces' assistants make for you, and their apps, here on this iPhone.")
                    .foregroundStyle(Theme.quietText(on: .raised))
                    .fixedSize(horizontal: false, vertical: true)
                if stadeum.reconnectHint {
                    Text("Your account is back, but not its Hive connection. Connect Hive again.")
                        .foregroundStyle(Theme.attention)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Connect Hive") { stadeum.connect(as: UIDevice.current.name) }
                    .buttonStyle(.peel(.outline, size: .touch))
            case .pairing(let pairing):
                StadeumPairingCode(pairing: pairing)
            case .connected, .needsPairing:
                if stadeum.status == .needsPairing {
                    Text("Hive no longer knows this iPhone. Connect it again to open your workspaces' work here.")
                        .foregroundStyle(Theme.attention)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Connect again") { stadeum.connect(as: UIDevice.current.name) }
                        .buttonStyle(.peel(.outline, size: .touch))
                }
                ForEach(stadeum.link?.peers ?? [], id: \.id) { peer in
                    LabeledContent(peer.name, value: "@" + peer.id)
                        .accessibilityElement(children: .combine)
                }
                ForEach(stadeum.link?.errors ?? [], id: \.org) { error in
                    LabeledContent(error.name, value: error.reason)
                        .foregroundStyle(Theme.quietText(on: .raised))
                }
                if stadeum.identified, stadeum.status == .connected {
                    Text(Stadeum.identifiedLine)
                        .foregroundStyle(Theme.quietText(on: .raised))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button { Task { refreshing = true; await stadeum.refreshNow(); refreshing = false } } label: {
                    Text("Refresh workspaces").buttonProgress(refreshing)
                }
                .buttonStyle(.peel(.outline, size: .touch))
                .disabled(refreshing)
                Button("Disconnect") { stadeum.disconnect() }
                    .buttonStyle(.peel(.ghost, size: .touch))
            }
            if let problem = stadeum.problem {
                Text(problem)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            PhoneSectionHeader(String(localized: "Hive"))
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)
    }
}

/// A Stadeum pairing waiting for the person's yes there: the code to
/// check, Open Stadeum and Cancel, each a row of its own in a list. In You ›
/// Stadeum and a tribe's Jamie row.
struct StadeumPairingCode: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.surface) private var surface
    let pairing: HiveClient.Pairing

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Approve this iPhone in Hive. Check the code matches:")
                .foregroundStyle(Theme.quietText(on: surface))
            Text(pairing.userCode)
                .phoneFont(.title)
                .monospaced()
                .textSelection(.enabled)
                .accessibilityLabel("Code \(pairing.userCode)")
        }
        .padding(.vertical, Theme.Space.xs)
        Button("Open Hive") { openURL(pairing.verificationUriComplete) }
            .buttonStyle(.peel(.primary, size: .touch))
        Button("Cancel") { model.stadeum.cancelPairing() }
            .buttonStyle(.peel(.ghost, size: .touch))
    }
}

/// You › Boxes (`AppModel.boxes`): the strut boxes this account is linked
/// to, each as its member. A tap opens the box's own strut UI as them,
/// where its apps are (`Boxes.page(of:)`); a swipe or a long press
/// forgets it here. Shown once there is something to show: a box is
/// linked from its own Connect, by its QR code or Open in Peel.
struct BoxesSection: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    /// The box whose page is being opened.
    @State private var opening: URL?

    var body: some View {
        let boxes = model.boxes
        if !boxes.links.isEmpty || boxes.linking != nil || boxes.problem != nil || boxes.notice != nil {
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
                ForEach([boxes.notice, boxes.problem].compactMap { $0 }, id: \.self) { line in
                    Text(line)
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.attention)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                PhoneSectionHeader(String(localized: "Stadeum servers"))
            } footer: {
                Text(BoxWords.howToLink)
            }
            .phoneRows(.grouped)
            .environment(\.surface, .raised)
        }
    }

    private func open(_ box: BoxLink) {
        opening = box.url
        Task {
            defer { opening = nil }
            if let page = await model.boxes.page(of: box) { router.orgPage = page }
        }
    }
}

extension Stadeum {
    /// Reads the workspaces' pinned apps, each on its own strut with the
    /// person's token: the iPhone has no strut to read through.
    @discardableResult
    func readWorkspaceApps() -> Task<Void, Never>? {
        readApps(own: nil, pinned: { try await WorkspaceApp.pinned(on: $0) })
    }
}

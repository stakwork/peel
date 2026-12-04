import OSLog
import PeelCore
import PeelUI
import SwiftUI
import UIKit

/// What the page sheet's camera/microphone prompt shows, one at a time,
/// mirroring `PageLocationPrompts`.
@MainActor @Observable
final class PageMediaPrompts {
    static let log = Logger(subsystem: "dev.peel.ios", category: "page-media")

    struct Ask: Identifiable {
        let id = UUID()
        let host: String
        let permissions: [SitePermission]
    }

    struct Answer: Sendable {
        var allowed = false
        var remember = false
    }

    var asking: Ask?
    /// Allowed once for this sheet, per origin and capability: not persisted.
    @ObservationIgnored var allowedOnce: [String: Set<SitePermission>] = [:]
    @ObservationIgnored private var waiting: CheckedContinuation<Answer, Never>?
    /// Requests that came while another was being asked (`waitForTurn`).
    @ObservationIgnored private var queued: [CheckedContinuation<Void, Never>] = []

    /// Returns once no question is on screen: a page asking for the camera
    /// and then the microphone before the first is answered gets the second
    /// question after the first, decided again with the first answer known,
    /// instead of a silent no.
    func waitForTurn() async {
        while waiting != nil {
            await withCheckedContinuation { queued.append($0) }
        }
    }

    func ask(host: String, permissions: [SitePermission]) async -> Answer {
        guard waiting == nil, !Task.isCancelled else { return Answer() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting = continuation
                asking = Ask(host: host, permissions: permissions)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.answer(Answer()) }
        }
    }

    func answer(_ answer: Answer) {
        asking = nil
        waiting?.resume(returning: answer)
        waiting = nil
        // Every queued request looks again; the first to ask takes the turn.
        let next = queued
        queued = []
        for request in next { request.resume() }
    }
}

/// Peel's own question before granting WebKit camera or microphone access:
/// who is asking and what they get, persisted per origin or allowed once.
struct PageMediaPromptSheet: View {
    let host: String
    let permissions: [SitePermission]
    let done: (PageMediaPrompts.Answer) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Only this site gets access, only while its page is open.")
                        .foregroundStyle(Theme.secondaryText)
                }
                Section {
                    Button("Allow") { done(.init(allowed: true, remember: true)) }
                    Button("Allow once") { done(.init(allowed: true, remember: false)) }
                    Button("Don't allow", role: .cancel) { done(.init(allowed: false, remember: true)) }
                }
            }
            .navigationTitle(PageMedia.promptTitle(host: host, permissions: permissions))
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}

/// You › Site permissions: each site's saved camera, microphone, and location
/// decisions, changed or forgotten.
struct SitePermissionsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingForgetAll = false

    var body: some View {
        let origins = model.sitePermissionOrigins
        List {
            if origins.isEmpty {
                Text("A site that asks for camera, microphone, or location appears here once you decide.")
                    .foregroundStyle(Theme.secondaryText)
            }
            ForEach(origins, id: \.self) { origin in
                let location = model.siteLocations.first { $0.origin == origin }
                let media = model.sitePermissions.filter { $0.origin == origin }
                NavigationLink {
                    SitePermissionDetail(origin: origin)
                } label: {
                    LabeledContent(host(of: origin), value: PageMedia.siteSummary(location: location, permissions: media))
                }
            }
            Section {
                if !origins.isEmpty {
                    Button("Forget all sites", role: .destructive) { confirmingForgetAll = true }
                }
                Button("Phone settings") { PageLocationAuthorizer.openSettings() }
            } footer: {
                Text("On iOS 26, site location is asked by the system's own prompt and is not listed here.")
            }
        }
        .navigationTitle("Site permissions")
        .confirmationDialog("Forget every site's choices?", isPresented: $confirmingForgetAll, titleVisibility: .visible) {
            Button("Forget all sites", role: .destructive) { model.forgetAllSitePermissions() }
        }
    }

    private func host(of origin: String) -> String { URL(string: origin)?.host() ?? origin }
}

private struct SitePermissionDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let origin: String

    var body: some View {
        let media = model.sitePermissions.filter { $0.origin == origin }
        let location = model.siteLocations.first { $0.origin == origin }
        List {
            if !media.isEmpty || location != nil {
                Section(URL(string: origin)?.host() ?? origin) {
                    ForEach(media) { grant in
                        Picker(PageMedia.label(for: grant.permission), selection: Binding<Bool?>(
                            get: { grant.allowed },
                            set: { value in
                                if let value {
                                    model.updateSitePermission(grant, allowed: value)
                                } else {
                                    model.removeSitePermission(origin: origin, permission: grant.permission)
                                }
                            }
                        )) {
                            Text("Allow").tag(Optional(true))
                            Text("Block").tag(Optional(false))
                            Text("Ask").tag(Optional<Bool>.none)
                        }
                    }
                    if let location {
                        Picker("Location", selection: Binding<Bool?>(
                            get: { location.allowed },
                            set: { value in
                                if let value {
                                    model.updateSiteLocation(location, allowed: value)
                                } else {
                                    model.removeSiteLocation(origin)
                                }
                            }
                        )) {
                            Text("Allow").tag(Optional(true))
                            Text("Block").tag(Optional(false))
                            Text("Ask").tag(Optional<Bool>.none)
                        }
                        if location.allowed {
                            Toggle("Precise location", isOn: Binding(
                                get: { location.precise }, set: { model.updateSiteLocation(location, precise: $0) }
                            ))
                        }
                    }
                }
                Section {
                    Button("Remove site", role: .destructive) {
                        model.removeAllPermissions(for: origin)
                        dismiss()
                    }
                } footer: {
                    Text("Removed, the site asks again next time.")
                }
            }
        }
        .navigationTitle("Site permissions")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: media.isEmpty && location == nil) { _, empty in
            if empty { dismiss() }
        }
    }
}

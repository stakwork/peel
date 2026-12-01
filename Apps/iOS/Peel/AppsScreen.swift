import PeelCore
import PeelUI
import SwiftUI
import UIKit

/// Apps, the tab between Payments and You: Talk to Jamie on each workspace
/// and each linked box that takes calls (docs/talk.md, docs/box-talk.md),
/// the apps opened last (Recent, as on the Mac: one tap each, no pins; Tom,
/// 2026-11-26), then the apps the Stadeum workspaces pinned as tabs, A–Z, each read and
/// opened on its workspace's own strut with the person's token
/// (`Stadeum.readApps`, `Stadeum.opening`; strut's specs/DESKTOP.md, "A
/// device with no strut of its own"). A tap opens one in the org page
/// sheet; pulling or Refresh reads them again. Each linked Stadeum server's
/// apps are listed beside them, read and opened on that server as its member
/// (`Boxes.readApps`, `Boxes.page(of:app:title:)`; docs/box-apps.md). The
/// Mac's twin is `AppsView`, which also lists the person's own, on its strut.
struct AppsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    @State private var query = ""
    @State private var historyHome: TalkHome?
    /// A source (`@workspace`, a server's name) the list is kept to; nil for all.
    @State private var source: String?
    /// Why a server's app did not open, in words.
    @State private var openProblem: String?
    /// A server's app being opened: another tap waits for it.
    @State private var opening: String?

    var body: some View {
        let stadeum = model.stadeum
        // Only workspaces still in use: none once Stadeum no longer knows this iPhone.
        let live = Set(stadeum.live.map(\.id))
        // The linked Stadeum servers' beside them: never in Stadeum (docs/box-apps.md).
        let boxes = model.boxes
        let apps = WorkspaceApp.ownFirst(stadeum.apps.filter { $0.peer.map(live.contains) ?? false } + boxes.listedApps)
        // Where each row comes from only when there are several.
        let several = Set(apps.map(\.source)).count > 1
        // The public apps opened here (a worker's Tasks) are listed with them, their server as the source.
        let opened = model.openedApps
        let sources = AppsListRow.sources(workspace: apps, opened: opened)
        // A source no longer listed, or the only one: all of them.
        let shownSource = sources.count > 1 && sources.contains(source ?? "") ? source : nil
        let shown = AppsListRow.merged(workspace: apps, opened: opened, query: query, source: shownSource)
        let unread = stadeum.unreadApps.compactMap { id in stadeum.live.first { $0.id == id }?.name }
            + boxes.unreadApps.map { BoxLink.title(of: $0) }
        let nowhere = stadeum.live.isEmpty && boxes.links.isEmpty
        // Not while searching: the search is of the apps.
        let homes = query.isEmpty ? model.talkHomes : []
        let listed = Set(apps.map(\.id))
        let recent = query.isEmpty && shownSource == nil ? model.recentApps().filter { listed.contains($0.id) } : []
        List {
            if !homes.isEmpty {
                Section {
                    ForEach(homes) { home in
                        Button { model.talk.talk(to: home) } label: { TalkRow(home: home) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("New conversation", systemImage: "mic") {
                                    model.talk.talk(to: home)
                                }
                                Button("History", systemImage: "clock.arrow.circlepath") {
                                    historyHome = home
                                }
                            }
                    }
                } header: {
                    PhoneSectionHeader(String(localized: "Talk to Jamie"))
                }
                .phoneRows()
            }
            if !recent.isEmpty {
                Section {
                    RecentApps(apps: recent) { open($0) }
                        .listRowSeparator(.hidden)
                } header: {
                    PhoneSectionHeader(String(localized: "Recent"))
                }
                .phoneRows()
            }
            Section {
                ForEach(shown) { row in
                    switch row {
                    case .workspace(let app):
                    Button {
                        open(app)
                    } label: {
                        AppRow(app: app, showsSource: several)
                    }
                    .buttonStyle(.plain)
                    // Copies a link to the app: nothing is sent, and it opens
                    // here only for someone with that workspace connected.
                    .contextMenu {
                        if let link = app.shareLink() {
                            Button("Share link", systemImage: "link") {
                                Clipboard.copy(link.absoluteString)
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                CopyFeedback.announce(String(localized: "Link copied"))
                            }
                        }
                    }
                    case .opened(let app):
                        if let link = app.link {
                            Button { router.open(link) } label: { OpenedAppRow(app: app) }
                                .buttonStyle(.plain)
                                // The app leaves the list; its connection stays under You, so a link someone sent never sticks.
                                .contextMenu {
                                    Button("Remove from Apps", systemImage: "minus.circle", role: .destructive) {
                                        model.forgetOpenedApp(app)
                                    }
                                }
                        }
                    }
                }
            } header: {
                if !recent.isEmpty { PhoneSectionHeader(String(localized: "All apps")) }
            } footer: {
                if !unread.isEmpty, !apps.isEmpty {
                    UnreadNote(names: unread)
                } else if apps.isEmpty, !homes.isEmpty, !stadeum.readingApps {
                    // Under the Talk rows rather than over the screen.
                    Text(nowhere ? String(localized: "Connect Hive under You to open the apps your workspaces pin.")
                         : unread.isEmpty ? String(localized: "Apps your Hive workspaces pin show here.")
                         : String(localized: "\(unread.joined(separator: ", ")) did not answer. Pull to try again."))
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.tertiaryText)
                }
            }
            .phoneRows()
        }
        .phoneList()
        .scrollEdges()
        .searchable(text: $query, prompt: Text("Search apps"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Off while a read is under way: another would cut it short.
                Button("Refresh", systemImage: "arrow.clockwise") { readApps() }
                    .disabled(nowhere || stadeum.readingApps)
            }
            if sources.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Source", selection: Binding(get: { shownSource }, set: { source = $0 })) {
                            Text("All").tag(String?.none)
                            ForEach(sources, id: \.self) { Text($0).tag(String?.some($0)) }
                        }
                    } label: {
                        Label("Filter by source", systemImage: shownSource == nil
                              ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                }
            }
        }
        .overlay {
            if !apps.isEmpty || !opened.isEmpty, shown.isEmpty {
                ContentUnavailableView.search(text: query.trimmingCharacters(in: .whitespaces))
            } else if apps.isEmpty, opened.isEmpty, !homes.isEmpty {
                // The Talk rows show; the apps section says why it is empty.
                if stadeum.readingApps { ProgressView() }
            } else if apps.isEmpty, opened.isEmpty {
                if nowhere {
                    ContentUnavailableView {
                        Label { Text("No Hive workspaces yet") } icon: { WorkspaceAppIcon(nil, size: 44) }
                    } description: {
                        Text("Connect Hive under You to open the apps your workspaces pin.")
                    }
                } else if stadeum.readingApps {
                    PeelSpinner()
                } else if !unread.isEmpty {
                    ContentUnavailableView {
                        Label { Text("Couldn't read the apps") } icon: { WorkspaceAppIcon(nil, size: 44) }
                    } description: {
                        Text("\(unread.joined(separator: ", ")) did not answer. Pull to try again.")
                    }
                } else {
                    ContentUnavailableView {
                        Label { Text("No apps yet") } icon: { WorkspaceAppIcon(nil, size: 44) }
                    } description: {
                        Text("Apps your Hive workspaces pin show here.")
                    }
                }
            }
        }
        .refreshable {
            // Which boxes take a Talk call, read beside their apps.
            async let calls: Void = model.boxes.readCalls()
            await readApps().value
            await calls
        }
        // Read again on opening, and when the workspaces or the servers change.
        .task(id: AppsSources(peers: stadeum.live.map(\.id), boxes: boxes.links.map(\.url))) { readApps() }
        .alert(String(localized: "Couldn't open it"), isPresented: Binding(
            get: { openProblem != nil }, set: { if !$0 { openProblem = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openProblem ?? "")
        }
        // Which linked boxes take a Talk call, unless read in the last minute.
        .task(id: model.boxes.links.map(\.url)) { await model.readCallBoxes() }
        .navigationDestination(item: $historyHome) { home in
            TalkHistoryScreen(home: home)
        }
        // Large, collapsing on scroll, as Chats and Payments.
        .navigationTitle("Apps")
    }

    /// Opens an app in Apps, kept for Recent: a workspace's on its own
    /// strut, a linked server's on that server as its member, never through
    /// Stadeum (which would take it for the Mac's).
    private func open(_ app: WorkspaceApp) {
        guard let box = app.box else {
            guard case .page(let page) = model.stadeum.opening(app) else { return }
            model.noteOpenedApp(app.id)
            router.openInApps(page)
            return
        }
        guard opening == nil, let link = model.boxes.links.first(where: { $0.url == box }) else { return }
        opening = app.id
        Task {
            defer { opening = nil }
            do {
                let page = try await model.boxes.page(of: link, app: app.name, title: app.title)
                model.noteOpenedApp(app.id)
                router.openInApps(page)
            } catch is CancellationError {
            } catch {
                openProblem = PeelError.noted(error, couldNot: String(localized: "open \(app.title)"))
            }
        }
    }

    /// Reads the workspaces' apps and the servers' at once; done when both are.
    @discardableResult
    private func readApps() -> Task<Void, Never> {
        let workspaces = model.stadeum.readWorkspaceApps()
        let servers = model.boxes.readApps()
        return Task {
            await workspaces?.value
            await servers.value
        }
    }
}

/// What the list is read from: read again when it changes.
private struct AppsSources: Hashable {
    let peers: [String]
    let boxes: [URL]
}

/// The apps opened last, newest first, in one row that scrolls sideways:
/// each its icon and title, a tap to open it.
private struct RecentApps: View {
    let apps: [WorkspaceApp]
    let open: (WorkspaceApp) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(apps) { app in
                    Chip(.field, action: { open(app) }) {
                        HStack(spacing: 7) {
                            WorkspaceAppIcon(app, size: 15)
                                .foregroundStyle(Theme.secondaryText)
                                .accessibilityHidden(true)
                            Text(app.title)
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.touchTarget)
                    }
                    .accessibilityHint("Opens it")
                }
            }
        }
        .scrollClipDisabled()
    }
}

/// One app: its icon, its title and what it is for, and under them where it
/// comes from (with several workspaces) and its version.
private struct AppRow: View {
    let app: WorkspaceApp
    let showsSource: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.md) {
            WorkspaceAppIcon(app, size: 20)
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.title)
                    .phoneFont(.row)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                if let about = app.about {
                    Text(about)
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(2)
                }
                if let caption = app.caption(showsSource: showsSource) {
                    Text(caption)
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.tertiaryText)
                        .lineLimit(1)
                }
                AppStatus(app: app)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .frame(minHeight: Theme.touchTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens it")
    }
}

/// A public app opened here: its title, and under it where it is and which app.
private struct OpenedAppRow: View {
    let app: OpenedPublicApp

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.md) {
            WorkspaceAppIcon(app.icon, size: 20)
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.title)
                    .phoneFont(.row)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text(app.caption)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.tertiaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .frame(minHeight: Theme.touchTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens it")
    }
}

/// Under the list: the workspaces whose apps the last read could not
/// read, their earlier ones still shown.
private struct UnreadNote: View {
    let names: [String]

    var body: some View {
        Text("Couldn't read \(names.joined(separator: ", ")) just now. Pull to try again.")
            .phoneFont(.secondary)
            .foregroundStyle(Theme.tertiaryText)
    }
}

/// A workspace or box to talk to Jamie on: its name, under it its handle
/// (a box's host), and a mic.
private struct TalkRow: View {
    let home: TalkHome

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: "waveform")
                .font(.system(size: 19))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(home.name)
                    .phoneFont(.row)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text(home.handle)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.tertiaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "mic")
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 7)
        .frame(minHeight: Theme.touchTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Talk to Jamie on \(home.name)")
        .accessibilityHint("Starts a voice call")
    }
}

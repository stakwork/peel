import PeelCore
import PeelUI
import SwiftUI

/// A linked Stadeum server's app in the detail column, opened from Apps
/// (docs/box-apps.md): that server's own strut UI showing the app alone, as
/// its member (`Boxes.page(of:app:title:)`, the token checked first), in
/// `BoxPageView`, the page of a server the call window shows, with its
/// rules. Its title, where it comes from, the star and Reload; no versions,
/// Share or window of its own, and no app wallet (the Mac's is for Peel's
/// own strut's pages). Made again each time it is shown: the app keeps its
/// data on the server.
struct BoxAppView: View {
    @Environment(AppModel.self) private var model
    let app: WorkspaceApp
    let link: BoxLink
    /// Bumped by Reload: the token checked and the page loaded again.
    @State private var loads = 0
    @State private var page: OrgPageRequest?
    /// Why it did not open, in words.
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            DetailHeader(title: app.title, subtitle: app.caption(showsSource: model.showsAppSources)) {
                WorkspaceApp.headerIcon(app.icon)
            } trailing: {
                FavoriteButton(app: app)
                IconButton("arrow.clockwise", help: String(localized: "Reload")) { loads += 1 }
            }
            if let page {
                BoxPageView(page: page, failed: { problem = String(localized: "\(app.title) didn't load.") }, keys: { _ in })
                    .id(page.id)
                    .opacity(problem == nil ? 1 : 0)
                    .overlay { if let problem { EmptyState(problem) } }
            } else if let problem {
                EmptyState(problem)
            } else {
                EmptyState(String(localized: "Loading…"))
            }
        }
        .task(id: loads) {
            page = nil
            problem = nil
            do {
                page = try await model.boxes.page(of: link, app: app.name, title: app.title)
            } catch is CancellationError {
            } catch {
                problem = PeelError.noted(error, couldNot: String(localized: "open \(app.title)"))
            }
        }
    }
}

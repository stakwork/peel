import PeelUI
import SwiftUI

/// Over a server's app opened at a version that is not live
/// (`OrgPageRequest.preview`, Apps' Open vN): the person tries it here
/// while everyone else still opens the live one. The Mac's twin is
/// `AppPreviewBar`.
struct AppPreviewBanner: View {
    let preview: OrgPageRequest.Preview

    var body: some View {
        Callout(.attention, detail: words, icon: .symbol("eye", Theme.attention))
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, 6)
            .background(.bar)
    }

    private var words: String {
        if let live = preview.live {
            String(localized: "Only you see \(preview.shown) · everyone else gets \(live)")
        } else {
            String(localized: "Only you see \(preview.shown)")
        }
    }
}

import SwiftUI

/// Under a link's question (`BoxLinkOffer`, `StadeumSignInOffer`): who a yes
/// makes the person there, and when to say yes. The name is someone else's
/// words: it stands on lines of its own, three at most, and draws nothing
/// past them, so it can't pass for Peel's and the rest stays in view.
struct LinkDetail: View {
    let person: String?
    let caution: String
    let size: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let person {
                VStack(alignment: .leading, spacing: 2) {
                    Text("You'll be linked as:", tableName: "Shared")
                    Text(verbatim: person)
                        .font(Theme.font(size, .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(3)
                        .clipped()
                }
            }
            Text(caution)
        }
        .font(Theme.font(size))
        .foregroundStyle(Theme.secondaryText)
        .fixedSize(horizontal: false, vertical: true)
    }
}

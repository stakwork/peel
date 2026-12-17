import Foundation
import SwiftUI
import PeelCore
import PeelUI

/// "Show more" under a long message's preview (`ChatRow.longPreview`), with
/// how much is left. It opens the whole text in the reader; the list never
/// grows to hold it.
struct ShowMoreButton: View {
    let preview: MessageMarkup.Preview
    let action: () -> Void

    #if os(macOS)
    private static let size = PeelButton.Size.sm
    #else
    private static let size = PeelButton.Size.md
    #endif

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button(String(localized: "Show more", table: "Shared"), action: action)
                .buttonStyle(.peel(.link, size: Self.size))
            if let left = Self.remaining(preview) {
                Text(left)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.top, 2)
    }

    /// "1,234 more lines", or the characters when the cut was mid-line.
    static func remaining(_ preview: MessageMarkup.Preview) -> String? {
        if preview.remainingLines >= 2 {
            return String(localized: "\(preview.remainingLines.formatted()) more lines", table: "Shared")
        }
        if preview.remainingCharacters == 1 { return String(localized: "1 more character", table: "Shared") }
        if preview.remainingCharacters > 1 {
            return String(localized: "\(preview.remainingCharacters.formatted()) more characters", table: "Shared")
        }
        return nil
    }
}

/// The reader's text, worked out off the main thread: the https links in it
/// (the only ones Peel opens from a message, as `LinkText` marks them),
/// by their range in the string as Foundation counts it.
enum ReaderLinks {
    static func find(in text: String) async -> [(NSRange, URL)] {
        await Task.detached(priority: .userInitiated) {
            guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
            let whole = NSRange(text.startIndex..., in: text)
            return detector.matches(in: text, range: whole).compactMap { match in
                guard let url = match.url, url.scheme?.lowercased() == "https" else { return nil }
                return (match.range, url)
            }
        }.value
    }
}

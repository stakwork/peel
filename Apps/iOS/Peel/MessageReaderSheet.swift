import SwiftUI
import UIKit
import PeelCore
import PeelUI

/// A long message whole, over the chat (`AppModel.reader`): who sent it and
/// when, then its text in a read-only text view. Not a row in a list: the
/// text view lays out only what is on screen, however long the message.
struct MessageReaderSheet: View {
    @Environment(AppModel.self) private var model
    let message: ReaderMessage

    var body: some View {
        ReaderTextView(text: message.text)
            .ignoresSafeArea(edges: .bottom)
            .background(Theme.background)
            .navigationTitle(message.sender)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(message.sender).font(.headline).lineLimit(1)
                        Text(message.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Copy text", table: "Shared"), systemImage: "doc.on.doc") { _ = Clipboard.copy(message.text) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done")) { model.closeReader() }
                }
            }
    }
}

/// The reader's text: a `UITextView` that is never edited. Its https links
/// open as any link in Peel does (`openURL`).
private struct ReaderTextView: UIViewRepresentable {
    @Environment(\.openURL) private var openURL
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 32, right: 12)
        view.adjustsFontForContentSizeCategory = true
        view.alwaysBounceVertical = true
        view.isFindInteractionEnabled = true
        view.delegate = context.coordinator
        view.linkTextAttributes = [.foregroundColor: UIColor.link]
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.openURL = openURL
        guard context.coordinator.shown != text else { return }
        context.coordinator.shown = text
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let base: [NSAttributedString.Key: Any] = [
            .font: UIFont.preferredFont(forTextStyle: .body),
            .foregroundColor: UIColor(Theme.text),
            .paragraphStyle: style,
        ]
        view.attributedText = NSAttributedString(string: text, attributes: base)
        view.setContentOffset(.zero, animated: false)
        // The links, found off the main thread, then marked if it still shows this text.
        context.coordinator.linking?.cancel()
        context.coordinator.linking = Task { @MainActor [weak view] in
            let links = await ReaderLinks.find(in: text)
            guard !Task.isCancelled, let view, context.coordinator.shown == text else { return }
            let storage = view.textStorage
            storage.beginEditing()
            for (range, url) in links where NSMaxRange(range) <= storage.length {
                storage.addAttribute(.link, value: url, range: range)
            }
            storage.endEditing()
        }
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.linking?.cancel()
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var shown: String?
        var linking: Task<Void, Never>?
        var openURL: OpenURLAction?

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content, let openURL else { return defaultAction }
            return UIAction { _ in openURL(url) }
        }
    }
}

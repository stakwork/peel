import AppKit
import SwiftUI
import PeelCore
import PeelUI

/// A long message whole, in the chat's side panel (`AppModel.reader`): who
/// sent it and when, then its text in a read-only text view. Not a row in a
/// list: the text view lays out only what is on screen, however long the
/// message, and gives selection, ⌘A, ⌘C and ⌘F for free.
struct MessageReaderPanel: View {
    @Environment(AppModel.self) private var model
    let message: ReaderMessage

    var body: some View {
        VStack(spacing: 0) {
            DetailHeader(title: message.sender, subtitle: message.date.formatted(date: .abbreviated, time: .shortened)) {
                EmptyView()
            } trailing: {
                IconButton("doc.on.doc", help: String(localized: "Copy text")) { _ = Clipboard.copy(message.text) }
                IconButton("xmark", help: String(localized: "Close (Escape)")) { model.closeReader() }
            }
            ReaderTextView(text: message.text)
        }
        .background(Theme.panel)
        .onExitCommand { model.closeReader() }
    }
}

/// The reader's text: an `NSTextView` (TextKit 2) that is never edited.
/// Its https links open as any link in Peel does (`openURL`): a tribe link in
/// Peel, a page in the web pane.
private struct ReaderTextView: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 18, height: 16)
        view.delegate = context.coordinator
        view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.openURL = openURL
        guard let view = scroll.documentView as? NSTextView, context.coordinator.shown != text else { return }
        context.coordinator.shown = text
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor(Theme.text),
            .paragraphStyle: Self.paragraph,
        ]
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: base))
        view.scroll(.zero)
        // The links, found off the main thread, then marked if it still shows this text.
        context.coordinator.linking?.cancel()
        context.coordinator.linking = Task { @MainActor [weak view] in
            let links = await ReaderLinks.find(in: text)
            guard !Task.isCancelled, let view, context.coordinator.shown == text, let storage = view.textStorage else { return }
            storage.beginEditing()
            for (range, url) in links where NSMaxRange(range) <= storage.length {
                storage.addAttribute(.link, value: url, range: range)
            }
            storage.endEditing()
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.linking?.cancel()
    }

    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style
    }()

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var shown: String?
        var linking: Task<Void, Never>?
        var openURL: OpenURLAction?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, let openURL else { return false }
            openURL(url)
            return true
        }
    }
}

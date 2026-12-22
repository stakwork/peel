import AgentKit
import SwiftUI
import PeelCore
import PeelUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Message text, for the Mac and the iPhone: the iPhone app compiles this
// file too (docs/design/iphone.md, "Components"). Plain SwiftUI over
// `MessageMarkup`, `Theme` and the model; nothing AppKit or UIKit.

/// Message text as `MessageMarkup` reads it: links, mentions, inline code
/// and emphasis marked, list items with a hanging indent, headings larger,
/// quotes behind a bar, ``` blocks as code. Its own view, so hovering the
/// row does not redo the parsing.
struct MessageText: View {
    @Environment(AppModel.self) private var model
    let text: String
    /// Where it was said, for what a mention of you looks like there; nil
    /// in the agent chat.
    let chat: String?
    /// The agent's reply: its links to messages open them (`LinkText`).
    let agentLinks: Bool
    /// The body's size: 14 on the Mac, 15 on the iPhone, where it scales
    /// with Dynamic Type. Code, list numbers and headings are sized from it.
    #if os(iOS)
    @ScaledMetric private var size: CGFloat
    #else
    private let size: CGFloat
    #endif

    init(text: String, chat: String?, agentLinks: Bool = false, size: CGFloat = 14) {
        self.text = text
        self.chat = chat
        self.agentLinks = agentLinks
        #if os(iOS)
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
        #else
        self.size = size
        #endif
    }

    var body: some View {
        let blocks = MessageMarkup.blocks(text)
        let myAliases = chat.map(model.mentionAliases(in:)) ?? []
        let found = model.search.flatMap { chat != nil && $0.chat == chat ? $0.query?.terms : nil } ?? []
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let line):
                    styled(line, myAliases, found)
                case .item(let line):
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                        Text("•").foregroundStyle(Theme.secondaryText)
                        styled(line, myAliases, found)
                    }
                    .padding(.leading, Theme.Space.xs)
                case .numbered(let number, let line):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(number).")
                            .font(Theme.font(size))
                            .monospacedDigit()
                            .foregroundStyle(Theme.secondaryText)
                        styled(line, myAliases, found)
                    }
                    .padding(.leading, Theme.Space.xs)
                case .heading(let level, let line):
                    styled(line, myAliases, found, font: Theme.font(size + (level == 1 ? 6 : level == 2 ? 3 : 1), .semibold))
                        .padding(.top, 2)
                case .quote(let line):
                    styled(line, myAliases, found)
                        .padding(.leading, Theme.Space.md)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Theme.secondaryText.opacity(0.4)).frame(width: 3)
                        }
                case .code(let code):
                    Text(AttributedString(code).highlighting(found))
                        .font(Theme.code(size - 1))
                        .lineSpacing(2)
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, Theme.Space.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.codeFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
            }
        }
        // On the container, so a selection runs across paragraphs and blocks.
        .selectableOnMac()
    }

    /// A line of text, with what the chat's search `found` lit. Web links
    /// render as tinted link objects (favicon, hostname, shortened page title,
    /// copy + sidebar + external browser icons) rather than raw URLs.
    @ViewBuilder
    private func styled(_ line: String, _ myAliases: Set<String>, _ found: [String], font: Font? = nil) -> some View {
        let segments = LinkSegment.split(MessageMarkup.inlines(line), agentLinks: agentLinks)
        if segments.allSatisfy({ if case .text = $0 { return true }; return false }) {
            #if os(macOS)
            let externalLinkIcon = true
            #else
            let externalLinkIcon = false
            #endif
            Text(LinkText.attributed(line, myAliases: myAliases, agentLinks: agentLinks, size: size,
                                     externalLinkIcon: externalLinkIcon).highlighting(found))
                .font(font ?? Theme.font(size))
                .lineSpacing(3)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let inlines):
                        #if os(macOS)
                        let externalLinkIcon = true
                        #else
                        let externalLinkIcon = false
                        #endif
                        Text(LinkText.attributed(inlines: inlines, myAliases: myAliases, agentLinks: agentLinks, size: size,
                                                 externalLinkIcon: externalLinkIcon).highlighting(found))
                            .font(font ?? Theme.font(size))
                            .lineSpacing(3)
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    case .links(let items):
                        LinkFlowLayout(spacing: 6) {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                LinkObjectBlock(url: item.url, customLabel: item.label)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Splits a line's inlines into prose runs and groups of web links so each web
/// link renders as a tinted `LinkObjectBlock` while prose keeps its formatting.
private enum LinkSegment {
    struct Item {
        let url: URL
        let label: String?
    }

    case text([MessageMarkup.Inline])
    case links([Item])

    static func split(_ inlines: [MessageMarkup.Inline], agentLinks: Bool) -> [LinkSegment] {
        var result: [LinkSegment] = []
        var textBuffer: [MessageMarkup.Inline] = []
        var linkBuffer: [Item] = []

        func flushText() {
            let trimmed = trimEdgeWhitespace(textBuffer)
            if !trimmed.isEmpty { result.append(.text(trimmed)) }
            textBuffer.removeAll()
        }

        func flushLinks() {
            if !linkBuffer.isEmpty {
                result.append(.links(linkBuffer))
                linkBuffer.removeAll()
            }
        }

        for inline in inlines {
            if let item = webLinkItem(for: inline, agentLinks: agentLinks) {
                if !textBuffer.isEmpty {
                    let onlySpace = textBuffer.allSatisfy {
                        $0.kind == nil && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    if onlySpace && !linkBuffer.isEmpty {
                        textBuffer.removeAll()
                    } else {
                        flushLinks()
                        flushText()
                    }
                }
                linkBuffer.append(item)
            } else {
                if !linkBuffer.isEmpty {
                    let onlySpace = inline.kind == nil && inline.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if onlySpace {
                        textBuffer.append(inline)
                        continue
                    }
                    flushLinks()
                }
                textBuffer.append(inline)
            }
        }
        flushLinks()
        flushText()
        return result
    }

    private static func webLinkItem(for inline: MessageMarkup.Inline, agentLinks: Bool) -> Item? {
        switch inline.kind {
        case .link(let url):
            guard WebPage.address(url) != nil, PublicAppLink(peelLink: url) == nil else { return nil }
            return Item(url: url, label: nil)
        case .namedLink(let url):
            if agentLinks && AgentMessageLink(url) != nil { return nil }
            guard WebPage.address(url) != nil, PublicAppLink(peelLink: url) == nil else { return nil }
            let trimmed = inline.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return Item(url: url, label: trimmed.isEmpty ? nil : trimmed)
        default:
            return nil
        }
    }

    private static func trimEdgeWhitespace(_ inlines: [MessageMarkup.Inline]) -> [MessageMarkup.Inline] {
        var items = inlines
        while let first = items.first, first.kind == nil {
            let trimmed = String(first.text.drop(while: \.isWhitespace))
            if trimmed.isEmpty {
                items.removeFirst()
            } else {
                items[0] = MessageMarkup.Inline(text: trimmed, kind: nil, emphasis: first.emphasis)
                break
            }
        }
        while let last = items.last, last.kind == nil {
            let trimmed = String(last.text.reversed().drop(while: \.isWhitespace).reversed())
            if trimmed.isEmpty {
                items.removeLast()
            } else {
                items[items.count - 1] = MessageMarkup.Inline(text: trimmed, kind: nil, emphasis: last.emphasis)
                break
            }
        }
        return items
    }
}

/// A tinted link object block: favicon (with clean globe fallback), hostname,
/// shortened page title, copy link button, sidebar button (opens in WebPane /
/// in-app sheet), and external browser arrow (opens in default browser tab).
private struct LinkObjectBlock: View {
    @Environment(\.openURL) private var openURL
    let url: URL
    let customLabel: String?

    @State private var hovering = false
    @State private var copiedAt: Date?

    private var cache: LinkPreviewCache { LinkPreviewCache.shared }

    var body: some View {
        let entry = cache.entry(for: url)
        let host = LinkMetadata.displayHost(for: url)
        let rawTitle = customLabel ?? entry?.title ?? LinkMetadata.fallbackPath(for: url)
        let shownTitle = rawTitle.map { LinkMetadata.shortenedTitle($0, limit: 44) }
        let isFallbackPath = customLabel == nil && entry?.title == nil && shownTitle != nil

        HStack(spacing: 0) {
            Button {
                openURL(url)
            } label: {
                HStack(spacing: 6) {
                    faviconView(data: entry?.faviconData)
                    Text(host)
                        .font(Theme.font(13, .semibold))
                        .foregroundStyle(Theme.link)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let shownTitle, !shownTitle.isEmpty {
                        Text("·")
                            .font(Theme.font(13))
                            .foregroundStyle(Theme.secondaryText.opacity(0.6))
                        Text(shownTitle)
                            .font(Theme.font(13))
                            .foregroundStyle(isFallbackPath ? Theme.secondaryText : Theme.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            #if os(macOS)
                            .frame(maxWidth: 230, alignment: .leading)
                            #else
                            .frame(maxWidth: 165, alignment: .leading)
                            #endif
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(shownTitle.map { "\(host) — \($0)" } ?? host)

            Rectangle()
                .fill(Theme.linkBlockDivider)
                .frame(width: 1, height: 16)

            HStack(spacing: 2) {
                Button {
                    guard Clipboard.copy(url.absoluteString) else { return }
                    copiedAt = .now
                    CopyFeedback.announce()
                } label: {
                    CopyLabel("Copy link", iconOnly: true, copiedAt: copiedAt)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy link")
                .accessibilityLabel("Copy \(host) link")

                Button {
                    openURL(url)
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in sidebar")
                .accessibilityLabel("Open \(host) in sidebar")

                Button {
                    openURL(WebPage.externalLink(for: url) ?? url)
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.secondaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in browser tab")
                .accessibilityLabel("Open \(host) in browser tab")
            }
            .padding(.horizontal, 3)
        }
        .background(
            hovering ? Theme.linkBlockHover : Theme.linkBlockFill,
            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .strokeBorder(Theme.linkBlockBorder, lineWidth: 1)
        )
        #if os(macOS)
        .onHover { hovering = $0 }
        #endif
        .onChange(of: url) { copiedAt = nil }
        .task(id: url) {
            cache.load(url)
        }
    }

    @ViewBuilder
    private func faviconView(data: Data?) -> some View {
        #if os(macOS)
        if let data, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 14, height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        } else {
            globeFallback
        }
        #else
        if let data, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 14, height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        } else {
            globeFallback
        }
        #endif
    }

    private var globeFallback: some View {
        Image(systemName: "globe")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Theme.secondaryText)
            .frame(width: 14, height: 14)
    }
}

/// Wraps multiple link blocks onto new lines cleanly when a message contains
/// several links side by side.
private struct LinkFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0, x + size.width > maxWidth {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            totalWidth = max(totalWidth, min(x - spacing, maxWidth))
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: totalWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Styles the inline markup of message text (`MessageMarkup.inlines`): https
/// links clickable, mentions and inline code set apart, emphasis in bold,
/// italic or struck through. Anything else stays plain text.
enum LinkText {
    /// A thread's original as its row shows it: the text with its inline
    /// markup styled as in a bubble. A message with no words of its own (a
    /// GIF, a deleted one, an attachment) keeps its `preview`.
    static func original(_ message: Message, myAliases: Set<String>, size: CGFloat) -> AttributedString {
        let words = message.shownText
        guard !message.deleted, message.type == MessageType.text, !words.isEmpty,
              message.giphy == nil else { return AttributedString(message.preview) }
        return attributed(words, myAliases: myAliases, size: size)
    }

    /// Mentions as a soft chip, gold when it names you (by one of `myAliases`,
    /// `AppModel.mentionAliases`) or @all; inline code in a monospaced face
    /// on a soft fill, without its backticks; https links in the link
    /// colour, as `MessageMarkup.linkLabel` words them (the host always
    /// whole; the full address is what opens); a `[text](https://…)` link as
    /// its text with its host beside it, so where it goes is never hidden.
    /// With `agentLinks`, in the agent's replies, a link to a message
    /// (`AgentMessageLink`) shows its text alone: it opens in Peel. `size`
    /// is the text's, which a mention matches and code sits a point under.
    static func attributed(_ text: String, myAliases: Set<String>, agentLinks: Bool = false,
                           size: CGFloat = 14, externalLinkIcon: Bool = false) -> AttributedString {
        attributed(inlines: MessageMarkup.inlines(text), myAliases: myAliases, agentLinks: agentLinks,
                   size: size, externalLinkIcon: externalLinkIcon)
    }

    static func attributed(inlines: [MessageMarkup.Inline], myAliases: Set<String>, agentLinks: Bool = false,
                           size: CGFloat = 14, externalLinkIcon: Bool = false) -> AttributedString {
        var result = AttributedString()
        for inline in inlines {
            var shown = AttributedString(inline.text)
            var externalURL: URL?
            switch inline.kind {
            case nil:
                break
            case .mention:
                let you = mentions(inline.text, aliases: myAliases)
                shown.font = Theme.font(size, you ? .semibold : .medium)
                shown.foregroundColor = you ? Theme.mentionYouText : Theme.mentionText
                shown.backgroundColor = you ? Theme.mentionYouFill : Theme.mentionFill
            case .code:
                shown.font = Theme.code(size - 1)
                shown.backgroundColor = Theme.codeFill
            case .link(let url):
                shown = AttributedString(MessageMarkup.linkLabel(inline.text, url: url))
                shown.link = url
                shown.foregroundColor = Theme.link
                if externalLinkIcon { externalURL = WebPage.externalLink(for: url) }
            case .namedLink(let url) where agentLinks && AgentMessageLink(url) != nil:
                shown.foregroundColor = Theme.link
                shown.link = url
            case .namedLink(let url):
                shown.foregroundColor = Theme.link
                // Isolated left to right, so a direction override in the
                // text before it cannot turn the host around.
                var host = AttributedString(" (\u{2066}\(MessageMarkup.destination(of: url) ?? url.absoluteString)\u{2069})")
                host.foregroundColor = Theme.secondaryText
                shown += host
                shown.link = url
                if externalLinkIcon { externalURL = WebPage.externalLink(for: url) }
            }
            var intent: InlinePresentationIntent = []
            if inline.emphasis.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if inline.emphasis.contains(.italic) { intent.insert(.emphasized) }
            if inline.emphasis.contains(.strikethrough) { intent.insert(.strikethrough) }
            if !intent.isEmpty { shown.inlinePresentationIntent = intent }
            result += shown
            if let externalURL {
                var space = AttributedString("\u{00A0}")
                space.foregroundColor = Theme.secondaryText
                var icon = AttributedString("\u{2197}\u{FE0E}")
                icon.link = externalURL
                icon.foregroundColor = Theme.secondaryText
                icon.font = Theme.font(max(size - 2, 10), .medium)
                result += space
                result += icon
            }
        }
        return result
    }
}

private extension View {
    /// Selectable on the Mac. On the iPhone a long press opens the
    /// message's menu, which has Copy (docs/design/iphone.md, "iOS patterns").
    @ViewBuilder func selectableOnMac() -> some View {
        #if os(macOS)
        textSelection(.enabled)
        #else
        self
        #endif
    }
}

extension AttributedString {
    /// With every occurrence of each of `terms` behind the search
    /// highlight, found as the index finds them (case and accents aside).
    func highlighting(_ terms: [String]) -> AttributedString {
        var result = self
        for term in terms where !term.isEmpty {
            var start = result.startIndex
            while start < result.endIndex,
                  let range = result[start...].range(of: term, options: MessageQuery.compareOptions) {
                result[range].backgroundColor = Theme.searchMatch
                start = range.upperBound
            }
        }
        return result
    }
}

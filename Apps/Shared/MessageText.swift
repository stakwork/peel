import AgentKit
import SwiftUI
import PeelCore
import PeelUI

// Message text, for the Mac and the iPhone: the iPhone app compiles this
// file too (docs/design/iphone.md, "Components"). Plain SwiftUI over
// `MessageMarkup`, `Theme` and the model; nothing AppKit or UIKit.

/// Message text as `MessageMarkup` reads it: links, mentions, inline code
/// and emphasis marked, list items with a hanging indent, headings larger,
/// quotes behind a bar, ``` blocks as code. Its own view, so hovering the
/// row does not redo the parsing, and parsed/styled blocks are cached so
/// re-measuring or redrawing does not re-run `MessageMarkup` or `NSDataDetector`.
struct MessageText: View {
    @Environment(AppModel.self) private var model
    let text: String
    /// Where it was said, for what a mention of you looks like there; nil
    /// in the agent chat.
    let chat: String?
    /// The agent's reply: its links to messages open them (`LinkText`).
    let agentLinks: Bool
    /// When true (the default, for standalone callers outside `MessageTable`),
    /// text past `MessageMarkup.LongText` starts collapsed with an inline
    /// incremental "Show more" / "Show less" toggle. Callers inside
    /// `MessageTable` (`ChatRow`) handle preview and virtualized `.textChunk`
    /// rows at the table level and pass `expandable: false`.
    let expandable: Bool
    /// The body's size: 14 on the Mac, 15 on the iPhone, where it scales
    /// with Dynamic Type. Code, list numbers and headings are sized from it.
    #if os(iOS)
    @ScaledMetric private var size: CGFloat
    #else
    private let size: CGFloat
    #endif

    @State private var revealedChunks = 1
    /// Chunks revealed per inline "Show more" click outside `MessageTable`.
    private static let inlinePageChunks = 6

    init(text: String, chat: String?, agentLinks: Bool = false, size: CGFloat = 14, expandable: Bool = true) {
        self.text = text
        self.chat = chat
        self.agentLinks = agentLinks
        self.expandable = expandable
        #if os(iOS)
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
        #else
        self.size = size
        #endif
    }

    var body: some View {
        let myAliases = chat.map(model.mentionAliases(in:)) ?? []
        let found = model.search.flatMap { chat != nil && $0.chat == chat ? $0.query?.terms : nil } ?? []
        if expandable, let preview = MessageMarkup.preview(of: text) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if revealedChunks <= 1 {
                    MessageBlocksView(text: preview.text, myAliases: myAliases, agentLinks: agentLinks,
                                      size: size, found: found)
                    LongMessageToggle.showMore(preview: preview) {
                        revealedChunks += Self.inlinePageChunks
                    }
                } else {
                    let allChunks = MessageMarkup.chunks(of: text)
                    let shown = allChunks.prefix(revealedChunks)
                    ForEach(Array(shown), id: \.index) { chunk in
                        MessageBlocksView(text: chunk.text, myAliases: myAliases, agentLinks: agentLinks,
                                          size: size, found: found)
                    }
                    HStack(spacing: Theme.Space.md) {
                        if shown.count < allChunks.count {
                            LongMessageToggle.showMoreButton {
                                revealedChunks += Self.inlinePageChunks
                            }
                        }
                        LongMessageToggle.showLess {
                            revealedChunks = 1
                        }
                    }
                }
            }
            .onChange(of: text) { revealedChunks = 1 }
        } else {
            MessageBlocksView(text: text, myAliases: myAliases, agentLinks: agentLinks,
                              size: size, found: found)
        }
    }
}

/// Renders one bounded piece of message text using `MessageTextCache`.
private struct MessageBlocksView: View {
    let text: String
    let myAliases: Set<String>
    let agentLinks: Bool
    let size: CGFloat
    let found: [String]

    var body: some View {
        #if os(macOS)
        let externalLinkIcon = true
        #else
        let externalLinkIcon = false
        #endif
        let blocks = MessageTextCache.blocks(
            for: text, myAliases: myAliases, agentLinks: agentLinks,
            size: size, externalLinkIcon: externalLinkIcon, found: found
        )
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let attributed):
                    styled(attributed)
                case .item(let attributed):
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                        Text("•").foregroundStyle(Theme.secondaryText)
                        styled(attributed)
                    }
                    .padding(.leading, Theme.Space.xs)
                case .numbered(let number, let attributed):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(number).")
                            .font(Theme.font(size))
                            .monospacedDigit()
                            .foregroundStyle(Theme.secondaryText)
                        styled(attributed)
                    }
                    .padding(.leading, Theme.Space.xs)
                case .heading(let level, let attributed):
                    styled(attributed, font: Theme.font(size + (level == 1 ? 6 : level == 2 ? 3 : 1), .semibold))
                        .padding(.top, 2)
                case .quote(let attributed):
                    styled(attributed)
                        .padding(.leading, Theme.Space.md)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Theme.secondaryText.opacity(0.4)).frame(width: 3)
                        }
                case .code(let attributed):
                    Text(attributed)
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

    private func styled(_ attributed: AttributedString, font: Font? = nil) -> some View {
        Text(attributed)
            .font(font ?? Theme.font(size))
            .lineSpacing(3)
            .foregroundStyle(Theme.text)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Bounded two-generation cache of parsed and styled blocks for `MessageText`,
/// avoiding repeated `MessageMarkup` and `NSDataDetector` passes on measure,
/// cell reuse, and chat switches.
@MainActor
private enum MessageTextCache {
    enum RenderedBlock {
        case paragraph(AttributedString)
        case item(AttributedString)
        case numbered(Int, AttributedString)
        case heading(Int, AttributedString)
        case quote(AttributedString)
        case code(AttributedString)
    }

    private struct Key: Hashable {
        let text: String
        let myAliases: Set<String>
        let agentLinks: Bool
        let size: CGFloat
        let externalLinkIcon: Bool
        let found: [String]
    }

    private static let maxPerGeneration = 256
    private static let maxCachedBytes = 16_384
    private static var current: [Key: [RenderedBlock]] = [:]
    private static var previous: [Key: [RenderedBlock]] = [:]

    static func blocks(
        for text: String, myAliases: Set<String>, agentLinks: Bool,
        size: CGFloat, externalLinkIcon: Bool, found: [String]
    ) -> [RenderedBlock] {
        guard text.utf8.count <= maxCachedBytes else {
            return build(text: text, myAliases: myAliases, agentLinks: agentLinks,
                         size: size, externalLinkIcon: externalLinkIcon, found: found)
        }
        let key = Key(text: text, myAliases: myAliases, agentLinks: agentLinks,
                      size: size, externalLinkIcon: externalLinkIcon, found: found)
        if let hit = current[key] { return hit }
        if let hit = previous[key] {
            store(hit, for: key)
            return hit
        }
        let built = build(text: text, myAliases: myAliases, agentLinks: agentLinks,
                          size: size, externalLinkIcon: externalLinkIcon, found: found)
        store(built, for: key)
        return built
    }

    private static func store(_ blocks: [RenderedBlock], for key: Key) {
        if current.count >= maxPerGeneration {
            previous = current
            current.removeAll(keepingCapacity: true)
        }
        current[key] = blocks
    }

    private static func build(
        text: String, myAliases: Set<String>, agentLinks: Bool,
        size: CGFloat, externalLinkIcon: Bool, found: [String]
    ) -> [RenderedBlock] {
        MessageMarkup.blocks(text).map { block in
            func style(_ line: String) -> AttributedString {
                LinkText.attributed(line, myAliases: myAliases, agentLinks: agentLinks,
                                    size: size, externalLinkIcon: externalLinkIcon).highlighting(found)
            }
            switch block {
            case .paragraph(let line): return .paragraph(style(line))
            case .item(let line): return .item(style(line))
            case .numbered(let number, let line): return .numbered(number, style(line))
            case .heading(let level, let line): return .heading(level, style(line))
            case .quote(let line): return .quote(style(line))
            case .code(let code): return .code(AttributedString(code).highlighting(found))
            }
        }
    }
}

/// Shared "Show more" / "Show less" controls for collapsed and expanded long
/// messages on both Mac and iPhone.
@MainActor
enum LongMessageToggle {
    #if os(macOS)
    private static let buttonSize = PeelButton.Size.sm
    private static let verticalPadding: CGFloat = 0
    #else
    private static let buttonSize = PeelButton.Size.md
    private static let verticalPadding: CGFloat = 4
    #endif

    static func showMore(preview: MessageMarkup.Preview, action: @escaping @MainActor () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            showMoreButton(action: action)
            if let remaining = remainingLabel(lines: preview.remainingLines, characters: preview.remainingCharacters) {
                Text(remaining)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.top, 2)
    }

    static func showMoreButton(action: @escaping @MainActor () -> Void) -> some View {
        Button(String(localized: "Show more", table: "Shared"), action: action)
            .buttonStyle(.peel(.link, size: buttonSize))
            .padding(.vertical, verticalPadding)
            .contentShape(Rectangle())
    }

    static func showLess(action: @escaping @MainActor () -> Void) -> some View {
        Button(String(localized: "Show less", table: "Shared"), action: action)
            .buttonStyle(.peel(.link, size: buttonSize))
            .padding(.vertical, verticalPadding)
            .contentShape(Rectangle())
            .padding(.top, 2)
    }

    static func remainingLabel(lines: Int, characters: Int) -> String? {
        if lines >= 2 {
            return String(localized: "\(lines.formatted()) more lines", table: "Shared")
        }
        if characters == 1 {
            return String(localized: "1 more character", table: "Shared")
        }
        if characters > 1 {
            return String(localized: "\(characters.formatted()) more characters", table: "Shared")
        }
        return nil
    }
}

extension EnvironmentValues {
    /// A row in a message list about to open or close part of itself, by
    /// its id: the list holds that row's top (`ChatListController.userExpanded`).
    @Entry var listRowExpanding: @MainActor (String) -> Void = { _ in }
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
        // Threads list rows clamp this to 1–2 lines; avoid typesetting huge messages.
        let bounded = words.utf8.count > 500 ? String(words.prefix(500)) : words
        return attributed(bounded, myAliases: myAliases, size: size)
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
        var result = AttributedString()
        for inline in MessageMarkup.inlines(text) {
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

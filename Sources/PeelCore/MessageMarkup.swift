import Foundation

/// What a message's text marks up: blocks (paragraphs, list items, headings,
/// quotes, fenced code) and, inside the text of a block, inline spans (code,
/// https links, `[text](https://…)` links, mentions) and emphasis (bold,
/// italic, strikethrough). Parsing only; how each looks is the client's.
public enum MessageMarkup {
    public enum Block: Equatable, Sendable {
        case paragraph(String)
        /// A line starting with "- ", "• " or "* ", without its marker.
        case item(String)
        /// A line starting with "1. " or "1) ": its number and the rest.
        case numbered(Int, String)
        /// A line starting with one to six "#" and a space: how many, and the rest.
        case heading(Int, String)
        /// Lines in a row starting with ">", without it.
        case quote(String)
        /// The lines between ``` fences, as typed.
        case code(String)
    }

    public struct Span: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case code
            case link(URL)
            /// `[text](https://…)`: the text shows, the link opens.
            case namedLink(URL)
            case mention
        }

        public let kind: Kind
        /// Where it sits in the text, backticks and brackets included.
        public let range: Range<String.Index>
        /// What shows: the text between the backticks for code, between the
        /// brackets for a named link, else the span itself.
        public let text: String
    }

    public struct Emphasis: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let bold = Emphasis(rawValue: 1)
        public static let italic = Emphasis(rawValue: 2)
        public static let strikethrough = Emphasis(rawValue: 4)
    }

    /// A piece of a block's text as it shows: plain text or a span, with the
    /// emphasis around it and the marks that made it taken out.
    public struct Inline: Equatable, Sendable {
        public let text: String
        /// Nil for plain text.
        public let kind: Span.Kind?
        public let emphasis: Emphasis

        public init(text: String, kind: Span.Kind?, emphasis: Emphasis) {
            self.text = text
            self.kind = kind
            self.emphasis = emphasis
        }
    }

    private static let fence = "```"
    private static let itemMarkers = ["- ", "• ", "* "]

    /// The text as paragraphs, list items, headings, quotes and code blocks.
    /// A fence nothing closes stays text, as an unmatched backtick does.
    public static func blocks(_ text: String) -> [Block] {
        // "\r\n" is one Character, so it would never split on "\n".
        let lines = (text.contains("\r\n") ? text.replacingOccurrences(of: "\r\n", with: "\n") : text)
            .split(separator: "\n", omittingEmptySubsequences: false)
        let closers = closers(lines, in: text)
        var blocks: [Block] = []
        var paragraph: [Substring] = []
        var quote: [Substring] = []
        func joined(_ lines: inout [Substring]) -> String? {
            // Blank lines beside a block are the gap the blocks already have.
            defer { lines = [] }
            // Found from both ends, not removed one at a time: removeFirst on
            // thousands of blank lines is quadratic.
            let blank = { (line: Substring) in line.allSatisfy(\.isWhitespace) }
            guard let start = lines.firstIndex(where: { !blank($0) }),
                  let end = lines.lastIndex(where: { !blank($0) }) else { return nil }
            return lines[start...end].joined(separator: "\n")
        }
        func flush() {
            if let text = joined(&quote) { blocks.append(.quote(text)) }
            if let text = joined(&paragraph) { blocks.append(.paragraph(text)) }
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(fence), let (code, end) = fencedCode(lines, from: index, closer: closers[index + 1]) {
                flush()
                blocks.append(.code(code))
                index = end + 1
                continue
            }
            index += 1
            if trimmed.hasPrefix(">") {
                if quote.isEmpty { flush() }
                let rest = trimmed.dropFirst()
                quote.append(rest.first == " " ? rest.dropFirst() : rest)
                continue
            }
            if !quote.isEmpty { flush() }
            if let marker = itemMarkers.first(where: { trimmed.hasPrefix($0) }) {
                flush()
                blocks.append(.item(String(trimmed.dropFirst(marker.count))))
            } else if let (level, rest) = marked(trimmed, by: heading) {
                flush()
                blocks.append(.heading(level, rest))
            } else if let (number, rest) = marked(trimmed, by: numbered) {
                flush()
                blocks.append(.numbered(number, rest))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    /// For each line, the first from it on that could close a fence, found
    /// once, so a message of many unclosed fences is not searched again
    /// from every one of them.
    private static func closers(_ lines: [Substring], in text: String) -> [Int?] {
        var closers = [Int?](repeating: nil, count: lines.count + 1)
        if text.contains(fence) {
            for index in lines.indices.reversed() {
                closers[index] = lines[index].trimmingCharacters(in: .whitespaces).hasSuffix(fence) ? index : closers[index + 1]
            }
        }
        return closers
    }

    /// Where `text` is code as `blocks` and `spans` read it: each fenced
    /// block, its fences included, and each inline code span. For text
    /// with no "\r\n" (`blocks` reads those as "\n").
    static func codeRanges(_ text: String) -> [Range<String.Index>] {
        guard text.contains("`") else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let closers = closers(lines, in: text)
        var ranges: [Range<String.Index>] = []
        var index = 0
        while index < lines.count {
            if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence),
               let (_, end) = fencedCode(lines, from: index, closer: closers[index + 1]) {
                ranges.append(lines[index].startIndex..<lines[end].endIndex)
                index = end + 1
            } else {
                index += 1
            }
        }
        return ranges + spans(in: text).filter { $0.kind == .code }.map(\.range)
    }

    /// "## Notes": one to six "#", a space, then text.
    private static let heading = try? NSRegularExpression(pattern: #"^(#{1,6}) +(\S.*)$"#)
    /// "12. Ship it" or "12) Ship it".
    private static let numbered = try? NSRegularExpression(pattern: #"^([0-9]{1,9})[.)] +(\S.*)$"#)

    /// The number a line's marker holds (a heading's "#" counted) and the
    /// text after it, when `pattern` matches the whole line.
    private static func marked(_ line: String, by pattern: NSRegularExpression?) -> (Int, String)? {
        guard let first = line.first, first == "#" || first.isASCIIDigit,
              let match = pattern?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let marker = Range(match.range(at: 1), in: line), let rest = Range(match.range(at: 2), in: line)
        else { return nil }
        let number = first == "#" ? line[marker].count : Int(line[marker]) ?? 0
        return (number, String(line[rest]))
    }

    /// The text on one line without its markup, bounded to a prefix of at
    /// most `maxCharacters` raw characters after skipping leading whitespace.
    /// Used for 1- and 2-line previews (sidebar, quotes, thread summaries) so
    /// a huge message never parses or passes hundreds of kilobytes to a
    /// single-line text view.
    public static func plainText(_ text: String, maxCharacters: Int) -> String {
        guard maxCharacters > 0 else { return "" }
        guard let first = text.firstIndex(where: { !$0.isWhitespace }) else { return "" }
        let rest = text[first...]
        if rest.utf8.count <= maxCharacters {
            return plainText(String(rest))
        }
        // Keep leading indentation on the first non-blank line so fenced code
        // and block markers read the same as on the full string.
        var start = first
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isNewline { break }
            start = prev
        }
        let slice = text[start...]
        let cut = nextCut(in: slice, maxCharacters: maxCharacters, maxLines: maxCharacters)
        let lastFence = slice.contains(fence) ? lastFenceLineStart(in: slice) : nil
        var inFence = false
        let formatted = formatChunk(slice[..<cut.end], startedInFence: false, inFence: &inFence, lastFenceLineStart: lastFence)
        return plainText(formatted ?? String(slice[..<cut.end]))
    }

    /// The text on one line without its markup, for previews: inline code as
    /// its text, a named link as its text, emphasis and block marks dropped
    /// (a numbered item keeps its number), a code block's lines joined, every
    /// line break a space.
    public static func plainText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        // Previews are drawn often, and most text has no markup to parse.
        if !text.contains(where: { $0.isNewline || "`*_~[".contains($0) }), !itemMarkers.contains(where: trimmed.hasPrefix),
           trimmed.first.map({ "#>".contains($0) || $0.isASCIIDigit }) != true {
            return trimmed
        }
        return blocks(text).map { block in
            switch block {
            case .paragraph(let text), .item(let text), .heading(_, let text), .quote(let text): plain(text)
            case .numbered(let number, let text): "\(number). " + plain(text)
            case .code(let code): code
            }
        }
        .flatMap { $0.split(whereSeparator: \.isNewline) }
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    }

    private static func plain(_ text: String) -> String {
        inlines(text).map(\.text).joined()
    }

    /// The code of a block opened on `lines[start]` and the index of the
    /// line that closes it: the same line for ```code```, else `closer`, the
    /// next line ending in ```. Nil when nothing closes it or it holds nothing.
    private static func fencedCode(_ lines: [Substring], from start: Int, closer: Int?) -> (String, Int)? {
        let opening = lines[start].trimmingCharacters(in: .whitespaces).dropFirst(fence.count)
        var code: [Substring] = []
        let end: Int
        if opening.count > fence.count, opening.hasSuffix(fence) {
            code = [opening.dropLast(fence.count)]
            end = start
        } else {
            guard let close = closer else { return nil }
            end = close
            // A language name after the fence is dropped, as the official
            // apps do; other text there is the first line of code.
            let first = opening.trimmingCharacters(in: .whitespaces)
            if !first.isEmpty, !isLanguageName(first) { code.append(Substring(first)) }
            code += lines[(start + 1)..<close]
            var closing = lines[close]
            while closing.last?.isWhitespace == true { closing.removeLast() }
            closing.removeLast(fence.count)
            if !closing.allSatisfy(\.isWhitespace) { code.append(closing) }
        }
        let joined = code.joined(separator: "\n").trimmingCharacters(in: .newlines)
        return joined.allSatisfy(\.isWhitespace) ? nil : (joined, end)
    }

    /// "swift", "ts", "c++", "objective-c".
    private static func isLanguageName(_ word: String) -> Bool {
        word.count <= 20 && word.allSatisfy { $0.isLetter || $0.isNumber || "+-#._".contains($0) }
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    /// The Mac app's mention pattern: `@` at the start of a word, up to the next space.
    private static let mention = try? NSRegularExpression(pattern: #"\B@[^\s]+"#)
    /// A run of backticks, text on one line with none in it, then the same
    /// run again: `code`, ``code``, ```code``` inside a line.
    private static let code = try? NSRegularExpression(pattern: #"(?<!`)(`+)([^`\n]+)\1(?!`)"#)
    /// `[text](address)`: text on one line with no brackets, an address with
    /// no space and no unbalanced parentheses (one level of balanced parens allowed).
    static let namedLink = try? NSRegularExpression(pattern: #"\[([^\[\]\n]++)\]\(((?:[^\s()]++|\([^\s()]*+\))++)\)"#)
    /// What marks emphasis: **bold**, __bold__, *italic*, _italic_, ~~struck~~.
    private static let emphasisMarks: Set<Character> = ["*", "_", "~"]

    /// Whether `text` could hold a web link, or more than `count` of them: each names its `https`.
    public static func mayLink(_ text: String, moreThan count: Int = 0) -> Bool {
        var found = 0, rest = text.startIndex..<text.endIndex
        while let next = text.range(of: "https", options: .caseInsensitive, range: rest) {
            found += 1
            if found > count { return true }
            rest = next.upperBound..<text.endIndex
        }
        return false
    }

    /// Inline code, https links (anything else stays text), `[text](https://…)`
    /// links and mentions, in order and never overlapping. A backtick inside
    /// a link is part of the link; a link or mention inside code is code.
    public static func spans(in text: String) -> [Span] {
        let whole = NSRange(text.startIndex..., in: text)
        // The detector is the costly part; only https links are kept.
        var links = (mayLink(text) ? detector?.matches(in: text, range: whole) ?? [] : []).compactMap { link($0, in: text) }
        // Tribe links (either form) and public-app links (`peel://open?url=…`) are Peel's own to open: found
        // here, as the detector reads only https. They win over an https address inside them.
        let own = (tribeLinks(in: text) + publicAppLinks(in: text) + serverScreenLinks(in: text)).sorted(by: inOrder)
        if !own.isEmpty { links = (own + links.filter(outside(own))).sorted(by: inOrder) }
        // A named link opens an address read as a link above (the whole of it), or
        // an `https://` address whose explicit `(...)` delimiters keep trailing
        // punctuation/marks (e.g. `.` or `_`) that prose link detection strips.
        if text.contains("](") {
            var next = links.startIndex
            let named: [Span] = (namedLink?.matches(in: text, range: whole) ?? []).compactMap { match in
                guard let range = Range(match.range, in: text), let label = Range(match.range(at: 1), in: text),
                      let address = Range(match.range(at: 2), in: text) else { return nil }
                while next < links.endIndex, links[next].range.lowerBound < address.lowerBound { next += 1 }
                if next < links.endIndex, links[next].range == address, case .link(let url) = links[next].kind {
                    return Span(kind: .namedLink(url), range: range, text: String(text[label]))
                }
                if let url = namedLinkURL(String(text[address])) {
                    return Span(kind: .namedLink(url), range: range, text: String(text[label]))
                }
                return nil
            }
            if !named.isEmpty {
                links = (named + links.filter(outside(named))).sorted(by: inOrder)
            }
        }
        // Links, codes and mentions each come in order and never overlap
        // their own kind, so every check below walks forward once: a long
        // message of many spans costs no more than its length.
        var codes: [Span] = []
        var from = text.startIndex
        var nextLink = links.startIndex
        while text[from...].contains("`"),
              let match = code?.firstMatch(in: text, options: .withTransparentBounds, range: NSRange(from..., in: text)),
              let range = Range(match.range, in: text), let inner = Range(match.range(at: 2), in: text) {
            // Opening inside a link: the backtick is the link's, and the
            // search goes on after it, so a later pair is still found.
            while nextLink < links.endIndex, links[nextLink].range.upperBound <= range.lowerBound { nextLink += 1 }
            if nextLink < links.endIndex, links[nextLink].range.lowerBound < range.lowerBound {
                from = links[nextLink].range.upperBound
                continue
            }
            codes.append(Span(kind: .code, range: range, text: String(text[inner])))
            from = range.upperBound
        }
        var spans = (codes + links.filter(outside(codes))).sorted(by: inOrder)
        if text.contains("@") {
            let mentions = (mention?.matches(in: text, range: whole) ?? []).compactMap { match -> Span? in
                guard let range = Range(match.range, in: text).map({ withoutClosingMarks(text, $0) }),
                      text[range].count > 1 else { return nil }
                return Span(kind: .mention, range: range, text: String(text[range]))
            }
            spans = (spans + mentions.filter(outside(spans))).sorted(by: inOrder)
        }
        return spans
    }

    /// `sphinx.chat://?…` and `peel://tribe?…`, not glued to a word before it, up to white space or a character no
    /// address holds.
    private static let tribeAddress = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:sphinx\.chat://\?|peel://tribe\?)[^\s<>"\[\]{}|\\^]+"#, options: .caseInsensitive)

    /// The tribe links in `text` (`TribeLink`, either form) as link spans, in order: trailing sentence
    /// punctuation, closing emphasis marks and an unbalanced `)` are not part of one, and a link that is
    /// not a well-formed tribe link stays text. Tapped, they open in Peel (`TribeRoute`), never in the system.
    static func tribeLinks(in text: String) -> [Span] {
        addressLinks(in: text, matching: tribeAddress) { TribeLink($0) != nil }
    }

    /// `peel://open?…`, not glued to a word before it, up to white space or a character no address holds.
    private static let publicAppAddress = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])peel://open\?[^\s<>"\[\]{}|\\^]+"#, options: .caseInsensitive)

    /// The `peel://open?url=<address>` links in `text` as link spans, in order, trimmed as tribe links are;
    /// kept only when `PublicAppLink(peelLink:)` accepts it, anything else stays text. Tapped, they open
    /// the public app in Peel, never in the system.
    static func publicAppLinks(in text: String) -> [Span] {
        addressLinks(in: text, matching: publicAppAddress) { address in
            URL(string: address).flatMap { PublicAppLink(peelLink: $0) } != nil
        }
    }

    /// `peel://server`, the screen for the person's own server, as a link.
    static func serverScreenLinks(in text: String) -> [Span] {
        addressLinks(in: text, matching: serverScreenAddress) { URL(string: $0).map(ServerScreenLink.isOne) == true }
    }

    private static let serverScreenAddress = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])peel://server(?![^\s<>"\[\]{}|\\^)*_.,;:!?'’”])"#, options: .caseInsensitive)

    /// The matches of `pattern` with trailing sentence punctuation, closing emphasis marks and an unbalanced
    /// `)` taken off, kept as link spans when `accepts` their address.
    private static func addressLinks(in text: String, matching pattern: NSRegularExpression?,
                                     accepts: (String) -> Bool) -> [Span] {
        guard text.contains("://") else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        return (pattern?.matches(in: text, range: whole) ?? []).compactMap { match -> Span? in
            guard var range = Range(match.range, in: text) else { return nil }
            while range.upperBound > range.lowerBound {
                let last = text[text.index(before: range.upperBound)]
                let address = text[range]
                let drop = ".,;:!?'*_~".contains(last)
                    || (last == ")" && address.filter { $0 == ")" }.count > address.filter { $0 == "(" }.count)
                guard drop else { break }
                range = range.lowerBound..<text.index(before: range.upperBound)
            }
            let address = String(text[range])
            guard accepts(address), let url = URL(string: address) else { return nil }
            return Span(kind: .link(url), range: range, text: address)
        }
    }

    /// `range` without the emphasis marks at its end, which close what is
    /// around a link or mention rather than belong to it: the detector reads
    /// "**https://a.co**" as "https://a.co**".
    private static func withoutClosingMarks(_ text: String, _ range: Range<String.Index>) -> Range<String.Index> {
        var end = range.upperBound
        while end > range.lowerBound, emphasisMarks.contains(text[text.index(before: end)]) { end = text.index(before: end) }
        return range.lowerBound..<end
    }

    /// An https link the detector found, without closing marks (read again
    /// without them). No `user@host`: the name before the @ is not where it goes.
    private static func link(_ match: NSTextCheckingResult, in text: String) -> Span? {
        guard var range = Range(match.range, in: text), var url = match.url else { return nil }
        let trimmed = withoutClosingMarks(text, range)
        if trimmed != range {
            range = trimmed
            let address = String(text[range])
            let all = NSRange(address.startIndex..., in: address)
            guard let again = detector?.firstMatch(in: address, range: all), again.range == all, let read = again.url
            else { return nil }
            url = read
        }
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.host?.isEmpty == false
        else { return nil }
        return Span(kind: .link(url), range: range, text: String(text[range]))
    }

    /// An `https` address inside `[text](address)` when the prose link detector
    /// stopped short (e.g. trailing `.` or `_` that is part of the URL, not
    /// sentence punctuation) or missed it. Keeps the same rules as `link(_:in:)`:
    /// `https` only, non-empty host, no user or password, and valid URL syntax.
    private static func namedLinkURL(_ raw: String) -> URL? {
        guard raw.count >= 8, raw.prefix(8).lowercased() == "https://",
              let parts = URLComponents(string: raw),
              let url = parts.url,
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private static func inOrder(_ a: Span, _ b: Span) -> Bool { a.range.lowerBound < b.range.lowerBound }

    /// A run of one emphasis mark between spans, and whether it can open or
    /// close (CommonMark's flanking rules: "a * b" and "snake_case" do neither).
    private struct Marks {
        let mark: Character
        /// The marks not yet matched, which still show.
        var shown: Range<String.Index>
        let opens: Bool
        let closes: Bool
    }

    private enum Piece {
        case text(Range<String.Index>)
        case span(Span)
        case marks(Marks)
    }

    /// The text as it shows: `spans` with plain text between, and emphasis
    /// marks that pair up taken out, what they hold emphasised. Marks are
    /// never read inside a span, so code shows as typed; a mark nothing
    /// closes shows as typed. Each kind of mark pairs on its own, so every
    /// mark is looked at once however the text nests.
    public static func inlines(_ text: String) -> [Inline] {
        // Plain text with none of the marker bytes skips span and emphasis work.
        let mayHaveMarkup = text.utf8.contains { (byte: UInt8) -> Bool in
            switch byte {
            case 0x2A, 0x5F, 0x7E, 0x60, 0x40, 0x3A: true
            default: false
            }
        }
        if !mayHaveMarkup {
            return text.isEmpty ? [] : [Inline(text: text, kind: nil, emphasis: [])]
        }
        var pieces: [Piece] = []
        var from = text.startIndex
        /// The text from `from` up to `end`, as plain text and runs of marks.
        func read(upTo end: String.Index) {
            var plainFrom = from
            while from < end {
                let mark = text[from]
                var runEnd = text.index(after: from)
                guard emphasisMarks.contains(mark) else {
                    from = runEnd
                    continue
                }
                while runEnd < end, text[runEnd] == mark { runEnd = text.index(after: runEnd) }
                if let marks = marks(mark, from..<runEnd, in: text) {
                    if plainFrom < from { pieces.append(.text(plainFrom..<from)) }
                    pieces.append(.marks(marks))
                    plainFrom = runEnd
                }
                from = runEnd
            }
            if plainFrom < end { pieces.append(.text(plainFrom..<end)) }
        }
        for span in spans(in: text) {
            read(upTo: span.range.lowerBound)
            pieces.append(.span(span))
            from = span.range.upperBound
        }
        read(upTo: text.endIndex)

        // Each pair adds its emphasis to the pieces between, counted at the
        // first piece and taken away after the last.
        let kinds: [Emphasis] = [.bold, .italic, .strikethrough]
        var change = kinds.map { _ in [Int](repeating: 0, count: pieces.count + 1) }
        var open: [Character: [Int]] = [:]
        for closer in pieces.indices {
            guard case .marks(var marks) = pieces[closer] else { continue }
            while marks.closes, !marks.shown.isEmpty, let opener = open[marks.mark]?.last,
                  case .marks(var opening) = pieces[opener] {
                let used = min(text[opening.shown].count, text[marks.shown].count) >= 2 ? 2 : 1
                opening.shown = opening.shown.lowerBound..<text.index(opening.shown.upperBound, offsetBy: -used)
                marks.shown = text.index(marks.shown.lowerBound, offsetBy: used)..<marks.shown.upperBound
                pieces[opener] = .marks(opening)
                if opening.shown.isEmpty { open[marks.mark]?.removeLast() }
                let kind = kinds.firstIndex(of: marks.mark == "~" ? .strikethrough : used == 2 ? .bold : .italic)!
                change[kind][opener + 1] += 1
                change[kind][closer] -= 1
            }
            if marks.opens, !marks.shown.isEmpty { open[marks.mark, default: []].append(closer) }
            pieces[closer] = .marks(marks)
        }

        var inlines: [Inline] = []
        // Plain text runs on until its emphasis changes or a span comes.
        var plain = ""
        var plainEmphasis: Emphasis = []
        func endPlain() {
            if !plain.isEmpty { inlines.append(Inline(text: plain, kind: nil, emphasis: plainEmphasis)) }
            plain = ""
        }
        var depth = kinds.map { _ in 0 }
        for (index, piece) in pieces.enumerated() {
            var emphasis: Emphasis = []
            for kind in kinds.indices {
                depth[kind] += change[kind][index]
                if depth[kind] > 0 { emphasis.insert(kinds[kind]) }
            }
            let shown: Substring
            switch piece {
            case .span(let span):
                endPlain()
                inlines.append(Inline(text: span.text, kind: span.kind, emphasis: emphasis))
                continue
            case .text(let range): shown = text[range]
            case .marks(let marks): shown = text[marks.shown]
            }
            guard !shown.isEmpty else { continue }
            if emphasis != plainEmphasis {
                endPlain()
                plainEmphasis = emphasis
            }
            plain += shown
        }
        endPlain()
        return inlines
    }

    /// A run of marks that can emphasise: one to three "*" or "_", or "~~".
    private static func marks(_ mark: Character, _ run: Range<String.Index>, in text: String) -> Marks? {
        let count = text[run].count
        guard mark == "~" ? count == 2 : count <= 3 else { return nil }
        let before = run.lowerBound > text.startIndex ? text[text.index(before: run.lowerBound)] : nil
        let after = run.upperBound < text.endIndex ? text[run.upperBound] : nil
        func blank(_ character: Character?) -> Bool { character?.isWhitespace ?? true }
        func punctuation(_ character: Character?) -> Bool { character.map { $0.isPunctuation || $0.isSymbol } ?? false }
        let left = !blank(after) && (!punctuation(after) || blank(before) || punctuation(before))
        let right = !blank(before) && (!punctuation(before) || blank(after) || punctuation(after))
        // "_" inside a word is the word's.
        let opens = mark == "_" ? left && (!right || punctuation(before)) : left
        let closes = mark == "_" ? right && (!left || punctuation(after)) : right
        return opens || closes ? Marks(mark: mark, shown: run, opens: opens, closes: closes) : nil
    }

    /// A link's host as the address names it, with its port: an
    /// international name in its `xn--` form, as the web pane's toolbar shows
    /// it, so a look-alike in another script cannot pass for the real one.
    public static func host(of url: URL) -> String? {
        url.host.map { name in
            let bracketed = name.contains(":") ? "[\(name)]" : name
            return url.port.map { "\(bracketed):\($0)" } ?? bracketed
        }
    }

    /// Where a link goes, as the person reads it beside a named link: the host of a public app's
    /// `peel://open` link (its address's, never "open"), the tribes server of a tribe link, else
    /// the address's own host (`host(of:)`). Nil when the address names none.
    public static func destination(of url: URL) -> String? {
        if let app = PublicAppLink(peelLink: url) { return app.host }
        if ServerScreenLink.isOne(url) { return nil }
        if url.scheme?.lowercased() == "peel" || url.scheme?.lowercased() == "sphinx.chat",
           let tribe = TribeLink(url.absoluteString) { return tribe.host }
        return host(of: url)
    }

    /// How a link reads in a message: a short address shows whole, scheme and
    /// all, so selecting it copies a working link; a web link longer than
    /// `limit` shortens to its host and the last `tail` characters (e.g.
    /// `stakwork.stadeum.ai/…b3e8f4`). The host is never cut and never
    /// disguised: one written in another script (a look-alike) shows as the
    /// address names it (`host(of:)`).
    public static func linkLabel(_ text: String, url: URL, limit: Int = 50, tail: Int = 6) -> String {
        // A public app's link carries its address percent-encoded: said as what it opens, the host never disguised.
        if let app = PublicAppLink(peelLink: url) {
            return app.app.map { "Open \($0) on \(app.host)" } ?? "Open \(app.host)"
        }
        let start = text.range(of: "://")?.upperBound ?? text.startIndex
        let hostEnd = text[start...].firstIndex { "/?#".contains($0) } ?? text.endIndex
        let shownHost = host(of: url)
        let normalized: String
        if let shownHost, text[start..<hostEnd].lowercased() != shownHost.lowercased() {
            normalized = text.replacingCharacters(in: start..<hostEnd, with: shownHost)
        } else {
            normalized = text
        }
        guard normalized.count > limit, WebPage.address(url) != nil, let shownHost else { return normalized }
        let rest = text[hostEnd...]
        let lead = rest.first == "/" ? "/…" : "…"
        let suffixCount = max(tail, 0)
        guard rest.count > suffixCount + lead.count else { return normalized }
        return shownHost + lead + String(rest.suffix(suffixCount))
    }

    /// The first link in a message's text, bare or named.
    public static func firstLink(in text: String) -> URL? {
        guard text.contains("://") else { return nil }
        for span in spans(in: text) {
            switch span.kind {
            case .link(let url), .namedLink(let url): return url
            default: continue
            }
        }
        return nil
    }

    /// Whether a span misses every one of `taken` (in order, none
    /// overlapping), for spans asked about in order.
    private static func outside(_ taken: [Span]) -> (Span) -> Bool {
        var next = taken.startIndex
        return { span in
            while next < taken.endIndex, taken[next].range.upperBound <= span.range.lowerBound { next += 1 }
            return next == taken.endIndex || !taken[next].range.overlaps(span.range)
        }
    }
}

// MARK: - Long message preview

extension MessageMarkup {
    /// Thresholds for collapsing very large messages to a preview, so a
    /// message list never lays out or typesets hundreds of kilobytes in one
    /// row: the whole text opens in the reader instead.
    public enum LongText {
        /// A message past either threshold starts collapsed to a preview.
        public static let collapseCharacters = 4_000
        public static let collapseLines = 60
        /// Maximum size of the collapsed preview; the whole message opens
        /// in the reader (`AppModel.openReader`), never inline in the list.
        public static let previewCharacters = 1_500
        public static let previewLines = 20
    }

    /// The collapsed view of a long message.
    public struct Preview: Equatable, Sendable {
        /// The leading slice shown while collapsed, with any open ``` code
        /// fence closed for display.
        public let text: String
        /// Lines remaining after `text` (at least 1 when `text` ended at a
        /// line break, else 0 when the cut was mid-line).
        public let remainingLines: Int
        /// Characters remaining after `text`.
        public let remainingCharacters: Int

        public init(text: String, remainingLines: Int, remainingCharacters: Int) {
            self.text = text
            self.remainingLines = remainingLines
            self.remainingCharacters = remainingCharacters
        }
    }

    /// Whether `text` (ignoring leading and trailing blank lines, as `blocks`
    /// does) exceeds either long-message threshold. Stops scanning as soon as
    /// a threshold is crossed, so huge strings return in O(threshold).
    public static func isLong(
        _ text: String,
        maxCharacters: Int = LongText.collapseCharacters,
        maxLines: Int = LongText.collapseLines
    ) -> Bool {
        guard text.utf8.count >= min(maxCharacters, maxLines) else { return false }
        guard let range = trimmedLinesRange(in: text) else { return false }
        let slice = text[range]
        guard slice.utf8.count >= min(maxCharacters, maxLines) else { return false }
        var chars = 0
        var lines = 1
        for ch in slice {
            chars += 1
            if chars > maxCharacters { return true }
            if ch.isNewline {
                lines += 1
                if lines > maxLines { return true }
            }
        }
        return false
    }

    /// A collapsed preview for `text` when it exceeds the long-message
    /// thresholds; `nil` for ordinary messages.
    public static func preview(
        of text: String,
        collapseCharacters: Int = LongText.collapseCharacters,
        collapseLines: Int = LongText.collapseLines,
        previewCharacters: Int = LongText.previewCharacters,
        previewLines: Int = LongText.previewLines
    ) -> Preview? {
        guard isLong(text, maxCharacters: collapseCharacters, maxLines: collapseLines),
              let range = trimmedLinesRange(in: text) else { return nil }
        let trimmed = text[range]
        let lastFence = trimmed.contains(fence) ? lastFenceLineStart(in: trimmed) : nil
        var cursor = trimmed.startIndex
        var inFence = false
        while cursor < trimmed.endIndex {
            let slice = trimmed[cursor...]
            let cut = nextCut(in: slice, maxCharacters: previewCharacters, maxLines: previewLines)
            let raw = trimmed[cursor..<cut.end]
            let startedInFence = inFence
            if let previewText = formatChunk(
                raw, startedInFence: startedInFence, inFence: &inFence, lastFenceLineStart: lastFence
            ) {
                guard cut.next < trimmed.endIndex else { return nil }
                let tail = trimmed[cut.next...]
                guard tail.contains(where: { !$0.isWhitespace }) else { return nil }
                if inFence, tail.trimmingCharacters(in: .whitespacesAndNewlines) == fence { return nil }
                let newlines = tail.utf8.reduce(0) { (count: Int, byte: UInt8) in
                    byte == 0x0A ? count + 1 : count
                }
                let remainingLines = cut.atNewline ? newlines + 1 : 0
                return Preview(text: previewText, remainingLines: remainingLines, remainingCharacters: tail.count)
            }
            if cut.next <= cursor { break }
            cursor = cut.next
        }
        return nil
    }

    /// The span from the start of the first non-blank line to the end of the
    /// last non-whitespace character; `nil` when `text` is all whitespace.
    private static func trimmedLinesRange(in text: String) -> Range<String.Index>? {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }),
              let last = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        var start = first
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isNewline { break }
            start = prev
        }
        return start..<text.index(after: last)
    }

    /// Finds where to end the next chunk inside `slice`, staying within
    /// `maxCharacters` and `maxLines`. Prefers a newline boundary, then a
    /// whitespace boundary, falling back to a character boundary for long
    /// unbroken tokens.
    private static func nextCut(
        in slice: Substring,
        maxCharacters: Int,
        maxLines: Int
    ) -> (end: String.Index, next: String.Index, atNewline: Bool) {
        let charLimit = max(maxCharacters, 1)
        let lineLimit = max(maxLines, 1)
        var chars = 0
        var lines = 1
        var lastNewline: (end: String.Index, next: String.Index, chars: Int)?
        var lastSpace: (index: String.Index, chars: Int)?
        var i = slice.startIndex
        while i < slice.endIndex {
            let ch = slice[i]
            let next = slice.index(after: i)
            if ch.isNewline {
                if lines >= lineLimit {
                    return (i, next, true)
                }
                lines += 1
                chars += 1
                lastNewline = (i, next, chars)
                if chars >= charLimit {
                    return (i, next, true)
                }
                i = next
                continue
            }
            chars += 1
            if ch.isWhitespace {
                lastSpace = (i, chars)
            }
            if chars >= charLimit {
                if let nl = lastNewline, nl.chars * 2 >= charLimit {
                    return (nl.end, nl.next, true)
                }
                if let sp = lastSpace, sp.chars * 2 >= charLimit {
                    return (sp.index, slice.index(after: sp.index), false)
                }
                return (next, next, false)
            }
            i = next
        }
        return (slice.endIndex, slice.endIndex, false)
    }

    /// The start index of the last line in `slice` whose trimmed text ends
    /// with `` ``` ``, matching `closers` in `blocks(_:)`.
    private static func lastFenceLineStart(in slice: Substring) -> String.Index? {
        var lineEnd = slice.endIndex
        while lineEnd > slice.startIndex {
            let search = slice[..<lineEnd]
            let lineStart: String.Index
            let nextLineEnd: String.Index
            if let nl = search.lastIndex(where: \.isNewline) {
                lineStart = slice.index(after: nl)
                nextLineEnd = nl
            } else {
                lineStart = slice.startIndex
                nextLineEnd = slice.startIndex
            }
            if slice[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces).hasSuffix(fence) {
                return lineStart
            }
            lineEnd = nextLineEnd
        }
        return nil
    }

    /// Formats one raw chunk with synthetic ``` fences when a fenced code
    /// block crosses the chunk's start or end, advancing `inFence`. Returns
    /// `nil` for whitespace-only or empty-fence-only continuation chunks.
    private static func formatChunk(
        _ raw: Substring,
        startedInFence: Bool,
        inFence: inout Bool,
        lastFenceLineStart: String.Index?
    ) -> String? {
        var lastOpenedAt: String.Index?
        if let lastFenceLineStart {
            var lineStart = raw.startIndex
            while lineStart < raw.endIndex {
                let lineEnd = raw[lineStart...].firstIndex(where: \.isNewline) ?? raw.endIndex
                let trimmed = raw[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces)
                if inFence {
                    if trimmed.hasSuffix(fence) {
                        inFence = false
                        lastOpenedAt = nil
                    }
                } else if trimmed.hasPrefix(fence) {
                    let opening = trimmed.dropFirst(fence.count)
                    let singleLine = opening.count > fence.count && opening.hasSuffix(fence)
                    if !singleLine, lastFenceLineStart > lineStart {
                        inFence = true
                        lastOpenedAt = lineStart
                    }
                }
                lineStart = lineEnd < raw.endIndex ? raw.index(after: lineEnd) : raw.endIndex
            }
        }

        // Fast path: neither boundary is inside a fenced code block.
        if !startedInFence && !inFence {
            return raw.contains(where: { !$0.isWhitespace }) ? String(raw) : nil
        }

        var body = raw
        var prefixFence = startedInFence
        var suffixFence = inFence

        // If this chunk started inside a fence and its first non-blank line is
        // only the closing ```, drop that closing line rather than emitting an
        // empty code block.
        if prefixFence {
            var scan = body.startIndex
            while scan < body.endIndex {
                let lineEnd = body[scan...].firstIndex(where: \.isNewline) ?? body.endIndex
                let lineTrimmed = body[scan..<lineEnd].trimmingCharacters(in: .whitespaces)
                if lineTrimmed.isEmpty {
                    scan = lineEnd < body.endIndex ? body.index(after: lineEnd) : body.endIndex
                    continue
                }
                if lineTrimmed == fence {
                    prefixFence = false
                    body = lineEnd < body.endIndex ? body[body.index(after: lineEnd)...] : body[body.endIndex...]
                }
                break
            }
        }

        // If this chunk ended right on an opening ``` line with no code lines
        // after it yet, drop that trailing opening line; the next chunk starts
        // with `startedInFence == true` and supplies the opening fence.
        if suffixFence, let opened = lastOpenedAt, opened >= body.startIndex {
            let openLineEnd = body[opened...].firstIndex(where: \.isNewline) ?? body.endIndex
            let afterOpen = openLineEnd < body.endIndex ? body[body.index(after: openLineEnd)...] : body[body.endIndex...]
            if !afterOpen.contains(where: { !$0.isWhitespace }) {
                suffixFence = false
                var trimEnd = opened
                if trimEnd > body.startIndex {
                    let prev = body.index(before: trimEnd)
                    if body[prev].isNewline { trimEnd = prev }
                }
                body = body[..<trimEnd]
            }
        }

        guard body.contains(where: { !$0.isWhitespace }) else { return nil }
        var out = ""
        if prefixFence { out += fence + "\n" }
        out += body
        if suffixFence { out += "\n" + fence }
        return out
    }
}

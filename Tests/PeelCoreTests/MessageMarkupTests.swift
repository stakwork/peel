import Foundation
import Testing
@testable import PeelCore

struct MessageMarkupTests {
    /// Each span as (kind, what shows, the source text it covers).
    private func spans(_ text: String) -> [(String, String, String)] {
        MessageMarkup.spans(in: text).map { span in
            let kind: String
            switch span.kind {
            case .code: kind = "code"
            case .link: kind = "link"
            case .namedLink: kind = "named"
            case .mention: kind = "mention"
            }
            return (kind, span.text, String(text[span.range]))
        }
    }

    /// Each piece as it shows, with what marks it: "b" bold, "i" italic,
    /// "s" struck, then a span's kind (a link's address).
    private func shown(_ text: String) -> [String] {
        MessageMarkup.inlines(text).map { inline in
            var marks: [String] = []
            if inline.emphasis.contains(.bold) { marks.append("b") }
            if inline.emphasis.contains(.italic) { marks.append("i") }
            if inline.emphasis.contains(.strikethrough) { marks.append("s") }
            switch inline.kind {
            case nil: break
            case .code: marks.append("code")
            case .link(let url): marks.append("link \(url.absoluteString)")
            case .namedLink(let url): marks.append("named \(url.absoluteString)")
            case .mention: marks.append("mention")
            }
            return marks.isEmpty ? inline.text : "\(inline.text)[\(marks.joined(separator: " "))]"
        }
    }

    private func kinds(_ text: String) -> [String] { spans(text).map(\.0) }

    @Test func inlineCodeDropsItsBackticks() {
        let text = "give the `repo-scoped concepts` from the generator"
        let found = spans(text)
        #expect(found.count == 1)
        #expect(found.first?.0 == "code")
        #expect(found.first?.1 == "repo-scoped concepts")
        #expect(found.first?.2 == "`repo-scoped concepts`")
    }

    @Test func severalSpansOnALine() {
        #expect(spans("`a` and `b`").map(\.1) == ["a", "b"])
    }

    @Test(arguments: ["a ` b", "``", "a `` b", "one `\ntwo`", "`` x ` y"])
    func unmatchedBackticksStayText(text: String) {
        #expect(kinds(text).isEmpty)
    }

    @Test func doubleAndTripleBackticksInALine() {
        #expect(spans("use ``code`` here").map(\.1) == ["code"])
        #expect(spans("use ```code``` here").map(\.1) == ["code"])
    }

    @Test func aBacktickInsideALinkStaysPartOfIt() {
        let text = "see https://example.com/a`b`c/d ok"
        #expect(kinds(text) == ["link"])
    }

    @Test func codeAfterABacktickInALinkIsStillFound() {
        let text = "see https://example.com/a`b and `c` too"
        let found = spans(text)
        #expect(found.map(\.0) == ["link", "code"])
        #expect(found.last?.1 == "c")
    }

    @Test func aLinkInsideCodeIsCode() {
        #expect(kinds("run `https://example.com/x` now") == ["code"])
    }

    @Test func aMentionInsideCodeIsCode() {
        #expect(kinds("type `@tom` to ping") == ["code"])
        #expect(kinds("@tom look at `x`") == ["mention", "code"])
    }

    @Test func onlyHttpsLinks() {
        #expect(kinds("https://example.com and http://example.com") == ["link"])
    }

    @Test func plainTextHasNoSpans() {
        #expect(kinds("nothing to see here").isEmpty)
    }

    @Test func emphasis() {
        #expect(shown("**b** *i* _j_ __c__ ~~s~~") == ["b[b]", " ", "i[i]", " ", "j[i]", " ", "c[b]", " ", "s[s]"])
    }

    @Test func nestedEmphasis() {
        #expect(shown("**bold *both* bold**") == ["bold [b]", "both[b i]", " bold[b]"])
        #expect(shown("***both***") == ["both[b i]"])
        #expect(shown("~~**gone**~~") == ["gone[b s]"])
    }

    @Test(arguments: ["**open", "close**", "a * b * c", "snake_case_name", "~one~", "****", "** a **"])
    func marksThatDoNotPairShowAsTyped(text: String) {
        #expect(shown(text) == [text])
    }

    @Test func marksInsideCodeAreCode() {
        #expect(shown("`**not bold**`") == ["**not bold**[code]"])
        #expect(shown("**`x`**") == ["x[b code]"])
        #expect(shown("*a `b*` c") == ["*a ", "b*[code]", " c"])
    }

    @Test func emphasisAroundALinkOrMentionIsNotTheirs() {
        #expect(shown("**https://a.co/x**") == ["https://a.co/x[b link https://a.co/x]"])
        #expect(shown("*@tom*") == ["@tom[i mention]"])
    }

    @Test func starItemsAndItalics() {
        #expect(MessageMarkup.blocks("* item\n*italic*") == [.item("item"), .paragraph("*italic*")])
        #expect(shown("*italic*") == ["italic[i]"])
    }

    @Test func namedLink() {
        #expect(shown("see [the docs](https://a.co/x) now") == ["see ", "the docs[named https://a.co/x]", " now"])
        #expect(spans("[a](https://a.co)").map(\.2) == ["[a](https://a.co)"])
    }

    @Test func namedLinkKeepsTrailingPunctuationAndLongQueryStrings() {
        let devopsURL = "https://strut.peel.stadeum.ai/?app=stadeum/devops/app&input=page%3Dinventory%26kind%3DDevOpsStorage%26open_id%3Dvol-0219a207e359c3d66%26q%3Dvol-0219a207e359c3d66%26jamie%3D1%26prompt%3DVolume%2Bpeel-os-build-data%2B%2528vol-0219a207e359c3d66%2529%2Bon%2Bpeel-os-build%2B%2528i-0946fe4e69926ca5b%2529%2Bis%2B84.0%2525%2Bfull.%2BPropose%2Ba%2Bread-only%2BSSM%2Bcommand%2Bto%2Binspect%2Bdisk%2Busage."
        let line = "- peel-os-build-data (`vol-0219a207e359c3d66`) — **84.0%** · [Chat with Jamie](\(devopsURL))"
        let links = MessageMarkup.spans(in: line).filter {
            if case .namedLink = $0.kind { return true }
            return false
        }
        #expect(links.count == 1)
        #expect(links.first?.text == "Chat with Jamie")
        if case .namedLink(let url)? = links.first?.kind {
            #expect(url.absoluteString == devopsURL)
        }
        #expect(shown("[docs](https://a.co/path_)") == ["docs[named https://a.co/path_]"])
        #expect(shown("[Swift](https://en.wikipedia.org/wiki/Swift_(programming_language))") == [
            "Swift[named https://en.wikipedia.org/wiki/Swift_(programming_language)]",
        ])
        #expect(shown("([docs](https://a.co/x))") == ["(", "docs[named https://a.co/x]", ")"])
    }

    @Test(arguments: [
        "[x](http://a.co)", "[x](javascript:alert)", "[x](file:///etc/passwd)", "[x](https://user@a.co)",
        "[x](sphinx.chat://?action=tribe)", "[x](a.co)",
    ])
    func namedLinksOnlyOpenHttps(text: String) {
        #expect(MessageMarkup.inlines(text).allSatisfy { $0.kind == nil })
        #expect(shown(text) == [text])
    }

    /// The welcome message's link: the Tasks app on a strut, its address percent-encoded.
    private static let tasks = "peel://open?url=https%3A%2F%2Fstrut.stadeum.stakwork.ai%2F%3Fapp%3Dstrut%2Fworker"

    @Test func aPublicAppLinkIsALinkLabelledByWhatItOpens() throws {
        let address = Self.tasks
        #expect(shown("Open \(address) now") == ["Open ", "\(address)[link \(address)]", " now"])
        let url = try #require(URL(string: address))
        #expect(MessageMarkup.linkLabel(address, url: url) == "Open strut/worker on strut.stadeum.stakwork.ai")
        let bare = try #require(URL(string: "peel://open?url=https%3A%2F%2Fa.co%2F"))
        #expect(MessageMarkup.linkLabel(bare.absoluteString, url: bare) == "Open a.co")
        let app = try #require(PublicAppLink(peelLink: url))
        #expect(app.app == "strut/worker" && app.host == "strut.stadeum.stakwork.ai")
        #expect(AgentArtifact.Handle.isAppName("strut/worker"))
    }

    @Test func aPublicAppLinkLosesItsTrailingPunctuation() {
        let address = Self.tasks
        #expect(shown("(\(address)).") == ["(", "\(address)[link \(address)]", ")."])
        #expect(shown("**\(address)**") == ["\(address)[b link \(address)]"])
        #expect(shown("see PEEL://OPEN?url=https%3A%2F%2Fa.co%2F, ok").count == 3)
    }

    @Test func aNamedLinkShowsWhereItGoes() throws {
        let tasks = try #require(URL(string: Self.tasks))
        #expect(MessageMarkup.destination(of: tasks) == "strut.stadeum.stakwork.ai")
        let web = try #require(URL(string: "https://a.co/x"))
        #expect(MessageMarkup.destination(of: web) == "a.co")
        let key = String(repeating: "ab", count: 33)
        let tribe = try #require(URL(string: "peel://tribe?pubkey=\(key)&host=tribes.sphinx.chat"))
        #expect(MessageMarkup.destination(of: tribe) == "tribes.sphinx.chat")
    }

    @Test func aNamedPublicAppLink() {
        let address = Self.tasks
        #expect(shown("[Open Tasks](\(address)) now") == ["Open Tasks[named \(address)]", " now"])
    }

    @Test(arguments: [
        "peel://open?url=http%3A%2F%2Fa.co%2F", "peel://open?url=https%3A%2F%2Fa.co%2F&x=1",
        "peel://open?url=https%3A%2F%2Fa.co%2F%3Fapp%3D..%2Fx", "peel://open?x=1", "peel://open/path?url=https%3A%2F%2Fa.co",
        "[x](peel://open?url=http%3A%2F%2Fa.co%2F)", "xpeel://open?url=https%3A%2F%2Fa.co%2F",
    ])
    func aPublicAppLinkPeelWouldNotOpenStaysText(text: String) {
        #expect(MessageMarkup.inlines(text).allSatisfy { $0.kind == nil })
        #expect(shown(text) == [text])
    }

    @Test func headingsQuotesAndNumbers() {
        let text = "# Title\n## Sub\n#tag\n####### seven\n> one\n>two\n\n> three\n1. first\n12) second\n3.no"
        #expect(MessageMarkup.blocks(text) == [
            .heading(1, "Title"), .heading(2, "Sub"), .paragraph("#tag\n####### seven"), .quote("one\ntwo"),
            .quote("three"), .numbered(1, "first"), .numbered(12, "second"), .paragraph("3.no"),
        ])
    }

    @Test func paragraphsAndItems() {
        #expect(MessageMarkup.blocks("hi\n- one\n• two\nbye") == [
            .paragraph("hi"), .item("one"), .item("two"), .paragraph("bye"),
        ])
    }

    @Test func fencedBlockKeepsItsLinesAndDropsTheLanguage() {
        let text = "before\n```swift\nlet a = 1\n    indented\n```\nafter"
        #expect(MessageMarkup.blocks(text) == [
            .paragraph("before"), .code("let a = 1\n    indented"), .paragraph("after"),
        ])
    }

    @Test func languageNameAfterASpaceIsDropped() {
        #expect(MessageMarkup.blocks("``` python\nprint(1)\n```") == [.code("print(1)")])
    }

    @Test func windowsLineEndings() {
        #expect(MessageMarkup.blocks("```swift\r\nlet a = 1\r\n```\r\n- one") == [.code("let a = 1"), .item("one")])
    }

    @Test func fencedBlockOnOneLine() {
        #expect(MessageMarkup.blocks("```ls -la```") == [.code("ls -la")])
    }

    @Test func fencedBlockWithCodeOnTheFenceLines() {
        #expect(MessageMarkup.blocks("```let a = 1\nlet b = 2```") == [.code("let a = 1\nlet b = 2")])
    }

    @Test func unclosedFenceStaysText() {
        #expect(MessageMarkup.blocks("```\nnot closed") == [.paragraph("```\nnot closed")])
    }

    @Test func emptyFenceStaysText() {
        #expect(MessageMarkup.blocks("```\n```") == [.paragraph("```\n```")])
    }

    @Test func blockMarkersInsideCodeAreCode() {
        #expect(MessageMarkup.blocks("```\n- not an item\n# nor\n> nor\n1. nor\n```") == [.code("- not an item\n# nor\n> nor\n1. nor")])
    }

    @Test func blankLinesBesideABlockAreDropped() {
        #expect(MessageMarkup.blocks("a\n\n```\nx\n```\n\nb") == [.paragraph("a"), .code("x"), .paragraph("b")])
    }

    @Test(arguments: [
        ("plain text", "plain text"),
        ("  spaced  ", "spaced"),
        ("- one item", "one item"),
        ("use `swift build` here", "use swift build here"),
        ("``a b`` and `c`", "a b and c"),
        ("```\nlet a = 1\n    let b = 2\n```", "let a = 1 let b = 2"),
        ("```swift\nx\n```", "x"),
        ("```ls -la```", "ls -la"),
        ("before\n\n```\ncode\n```\nafter", "before code after"),
        ("- one `two`\n- three", "one two three"),
        ("line one\r\nline two", "line one line two"),
        ("an unmatched ` stays", "an unmatched ` stays"),
        ("```\nnot closed", "``` not closed"),
        ("https://a.example/`x`/b", "https://a.example/`x`/b"),
        ("@ann see `x`", "@ann see x"),
        ("  \n\n  ", ""),
        ("**bold** and _it_ ~~not~~", "bold and it not"),
        ("# Title\n> quoted", "Title quoted"),
        ("1. one\n2. two", "1. one 2. two"),
        ("see [docs](https://a.co/x)", "see docs"),
        ("snake_case", "snake_case"),
        ("`**x**`", "**x**"),
    ])
    func plainText(_ text: String, _ expected: String) {
        #expect(MessageMarkup.plainText(text) == expected)
    }

    @Test func boundedPlainTextMatchesShortTextAndCapsHugeMessages() {
        #expect(MessageMarkup.plainText("hello **there**", maxCharacters: 500) == "hello there")
        let leadingBlanks = String(repeating: "\n", count: 32_000) + "first real line"
        #expect(MessageMarkup.plainText(leadingBlanks, maxCharacters: 500) == "first real line")
        let huge = (1...3_446).map { "Task \($0): plain catalogue entry number \($0)" }.joined(separator: "\n")
        let capped = MessageMarkup.plainText(huge, maxCharacters: 500)
        #expect(capped.hasPrefix("Task 1: plain catalogue entry number 1"))
        #expect(capped.count <= 500)
        let hugeCode = "```swift\n" + (1...500).map { "let line\($0) = \($0)" }.joined(separator: "\n") + "\n```"
        let cappedCode = MessageMarkup.plainText(hugeCode, maxCharacters: 200)
        #expect(cappedCode.hasPrefix("let line1 = 1"))
        #expect(!cappedCode.contains("```"))
    }

    @Test func firstLinkFindsLinksOutsideCode() {
        #expect(MessageMarkup.firstLink(in: "plain text with **emphasis** and no address") == nil)
        #expect(MessageMarkup.firstLink(in: "run `https://example.com/x` now") == nil)
        #expect(MessageMarkup.firstLink(in: "see https://a.co/x and https://b.co") == URL(string: "https://a.co/x"))
        #expect(MessageMarkup.firstLink(in: "see [docs](https://a.co/docs) now") == URL(string: "https://a.co/docs"))
    }

    @Test func ordinaryMessagesAreNotCollapsed() {
        let normal = (1...20).map { "Line \($0) of a normal message." }.joined(separator: "\n")
        #expect(!MessageMarkup.isLong(normal))
        #expect(MessageMarkup.preview(of: normal) == nil)
        let blanksOnly = String(repeating: "\n", count: 32_000) + "a"
        #expect(!MessageMarkup.isLong(blanksOnly))
        #expect(MessageMarkup.preview(of: blanksOnly) == nil)
    }

    /// A 3,446-line catalogue (a tribe's update, as seen live) collapses to a
    /// bounded preview, and the counts it shows add up to the rest.
    @Test func hugePlainCatalogueCollapsesToABoundedPreview() throws {
        var lines = (1...3_446).map { "Item \($0): catalogue description for task #\($0) — status open" }
        lines[1_000] = ""
        let text = lines.joined(separator: "\n")
        #expect(MessageMarkup.isLong(text))

        let preview = try #require(MessageMarkup.preview(of: text))
        let previewLines = preview.text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(previewLines.count <= MessageMarkup.LongText.previewLines)
        #expect(preview.text.count <= MessageMarkup.LongText.previewCharacters)
        #expect(preview.remainingLines == 3_446 - previewLines.count)
        #expect(text.hasPrefix(preview.text))
    }

    /// A huge message on one line (a 258K-character DM) cuts at a word, and
    /// one unbroken token cuts at a character, never past the bounds.
    @Test func hugeSingleLineMessageCutsCleanlyAtWordOrCharacterBoundaries() throws {
        let singleLine = (1...20_000).map { "word\($0)" }.joined(separator: " ")
        #expect(MessageMarkup.isLong(singleLine))
        let preview = try #require(MessageMarkup.preview(of: singleLine))
        #expect(preview.remainingLines == 0)
        #expect(preview.remainingCharacters > 0)
        #expect(preview.text.count <= MessageMarkup.LongText.previewCharacters)
        #expect(singleLine.hasPrefix(preview.text))

        let unbroken = String(repeating: "x", count: 10_000)
        let cut = try #require(MessageMarkup.preview(of: unbroken))
        #expect(cut.text.count <= MessageMarkup.LongText.previewCharacters)
        #expect(cut.text.count + cut.remainingCharacters == unbroken.count)
    }

    /// A preview that stops inside a ``` block closes it, so the bubble still
    /// draws code as code.
    @Test func aPreviewCutInsideACodeBlockClosesIt() throws {
        let codeLines = (1...120).map { "let value\($0) = \($0)" }
        let text = "Intro line\n```swift\n" + codeLines.joined(separator: "\n") + "\n```\nClosing line"
        #expect(MessageMarkup.isLong(text))

        let preview = try #require(MessageMarkup.preview(of: text))
        let previewBlocks = MessageMarkup.blocks(preview.text)
        #expect(previewBlocks.first == .paragraph("Intro line"))
        if case .code = previewBlocks.last {
            // Fence closed cleanly for the preview.
        } else {
            Issue.record("expected the preview to close the open code block, got \(previewBlocks)")
        }
    }
}

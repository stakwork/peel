import CryptoKit
import Foundation

/// Names as docs/FORMATS.md allows them.
enum RunNames {
    /// A server, an action or a secret.
    static func isName(_ name: String) -> Bool { name.wholeMatch(of: /[a-z0-9\-]{1,40}/) != nil }
    /// A step type: names with slashes between them.
    static func isStep(_ name: String) -> Bool {
        name.utf8.count <= 80 && name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isName(String($0)) }
    }
    static func isField(_ name: String) -> Bool { name.wholeMatch(of: /[a-z][a-z0-9_]{0,39}/) != nil }
    /// A name for people: one short line, nothing hidden in it.
    static func isLabel(_ text: String, kept: Bool = false) -> Bool { text.utf8.count <= 80 && (kept || !TextLine.isBlank(text)) && !TextLine.hides(text) }
    /// A value's text: what cannot be shown whole is never signed.
    static func isInput(_ text: String) -> Bool { text.utf8.count <= 4096 && !TextLine.hides(text) }
    /// A request's id: 32 lowercase hex characters.
    static func isID(_ id: String) -> Bool { id.wholeMatch(of: /[0-9a-f]{32}/) != nil }
}

/// An action the server can do (the body of a signed `workflow`): what it is
/// called, what it asks for and within which limits.
struct RunAction: Sendable, Equatable {
    struct Field: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            case pattern(NSRegularExpression)
            case options([String])
            case int(min: Int64, max: Int64)
            case bool
        }

        let name: String
        let label: String
        let kind: Kind

        /// It as a reader is told of it, limits and all.
        var json: SignedJSON {
            var json: [String: SignedJSON] = ["label": .string(label)]
            switch kind {
            case .pattern(let regex):
                json["type"] = .string("string")
                // As its author wrote it: without what makes it match the whole.
                json["pattern"] = .string(String(regex.pattern.dropFirst("\\A(?:".count).dropLast(")\\z".count)))
            case .options(let options): (json["type"], json["enum"]) = (.string("string"), .array(options.map(SignedJSON.string)))
            case .int(let min, let max): (json["type"], json["min"], json["max"]) = (.string("int"), .int(min), .int(max))
            case .bool: json["type"] = .string("bool")
            }
            return .object(json)
        }
    }

    let name: String
    /// `hex(sha256(JCS(body)))`: what a request names it by.
    let hash: String
    let level: RunLevel
    let steps: [String]
    /// How many seconds apart it runs by itself; nil for one that runs when asked.
    let every: Int64?
    let title: String
    let fields: [Field]
    private let titleParts: [Part]

    /// What the author says each step does, by the step's name.
    private let does: [String: String]

    /// The runner's own steps: they reach nothing but its notes and reports.
    private static let plainSteps: Set = ["if", "foreach", "wait", "log", "state/get", "state/set", "report", "alert"]

    /// `kept` is one approved here before. Words that show nothing, and a look that
    /// says what it changes, are refused only since: it can still be renewed, and shown.
    init(_ body: SignedJSON, kept: Bool = false) throws {
        hash = SHA256.hash(data: body.canonical).hex
        var top = try SignedFields(body)
        name = try top.string("name")
        guard RunNames.isName(name), try top.int("version") >= 1 else { throw SignedJSON.Unreadable() }
        _ = try top.string("yaml")
        var manifest = try SignedFields(top.value("manifest"))
        try top.done()

        guard let level = RunLevel(rawValue: try manifest.string("level")), level != .author else { throw SignedJSON.Unreadable() }
        self.level = level
        guard let inputs = try manifest.value("input").object, inputs.keys.allSatisfy(RunNames.isField) else { throw SignedJSON.Unreadable() }
        if let every = manifest.optional("every") {
            guard level == .look, inputs.isEmpty, let seconds = every.int, seconds >= 10 else { throw SignedJSON.Unreadable() }
            self.every = seconds
        } else {
            self.every = nil
        }
        steps = try SignedFields.names(manifest.value("steps"), RunNames.isStep)
        var does: [String: String] = [:]
        if let words = manifest.optional("does") {
            guard let words = words.object else { throw SignedJSON.Unreadable() }
            for (step, said) in words {
                guard steps.contains(step), let said = said.string, RunNames.isLabel(said, kept: kept) else { throw SignedJSON.Unreadable() }
                does[step] = said
            }
        }
        // It only looks, and names what it changes: no runner takes it, so nobody is asked to.
        guard kept || level != .look || does.isEmpty else { throw SignedJSON.Unreadable() }
        self.does = does
        let secrets = try manifest.value("secrets")
        if secrets != .array([]) { _ = try SignedFields.names(secrets, RunNames.isName) }
        title = try manifest.string("title")
        fields = try inputs.map { try Self.field(name: $0, json: $1, kept: kept) }.sorted { $0.name < $1.name }
        try manifest.done()
        guard title.utf8.count <= 200, kept || !TextLine.isBlank(title), !TextLine.hides(title), let parts = Self.parts(of: title, fields: inputs.keys) else {
            throw SignedJSON.Unreadable()
        }
        titleParts = parts
    }

    private static func field(name: String, json: SignedJSON, kept: Bool) throws -> Field {
        var fields = try SignedFields(json)
        let label = try fields.string("label")
        let kind: Field.Kind
        switch try fields.string("type") {
        case "string":
            // One rule, not both, and never none.
            switch (fields.optional("pattern"), fields.optional("enum")) {
            case (.some(let pattern), nil): kind = .pattern(try expression(pattern.string ?? ""))
            case (nil, .some(let options)): kind = .options(try SignedFields.names(options, RunNames.isInput))
            default: throw SignedJSON.Unreadable()
            }
        case "int":
            let (low, high) = (try fields.int("min"), try fields.int("max"))
            guard low <= high else { throw SignedJSON.Unreadable() }
            kind = .int(min: low, max: high)
        case "bool": kind = .bool
        default: throw SignedJSON.Unreadable()
        }
        try fields.done()
        guard RunNames.isLabel(label, kept: kept) else { throw SignedJSON.Unreadable() }
        return Field(name: name, label: label, kind: kind)
    }

    /// A pattern that means the same here, in Rust and in JavaScript, made to
    /// match a whole value. What they read differently is refused: a backslash
    /// before anything but the characters that need one (`\d` differs, and
    /// `\<` is a word's start in Rust), `(?…)` other than `(?:…)`, and sets
    /// inside a class.
    private static func expression(_ pattern: String) throws -> NSRegularExpression {
        guard (1...200).contains(pattern.utf8.count), pattern.allSatisfy(\.isASCII), !TextLine.hides(pattern),
              !pattern.replacing(/\\[\^$\\.*+?()\[\]{}|\/]/, with: "").contains("\\"),
              !pattern.replacing("(?:", with: "(").contains("(?"),
              !["[[", "[:", "&&", "--", "~~"].contains(where: pattern.contains),
              // On its own first, so it can't close the group put around it.
              (try? NSRegularExpression(pattern: pattern)) != nil,
              let whole = try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z") else { throw SignedJSON.Unreadable() }
        return whole
    }

    /// `input` within this action's limits: each field there, none other.
    /// Its values as the person reads them, the title's own first.
    func values(_ input: SignedJSON) throws(RunProblem) -> [RunReview.Value] {
        guard var left = input.object else { throw .unreadable }
        var values: [String: RunReview.Value] = [:]
        for field in fields {
            guard let json = left.removeValue(forKey: field.name), let text = Self.text(json, for: field) else {
                throw .badValue(field.label)
            }
            values[field.name] = RunReview.Value(name: field.name, label: field.label, text: text)
        }
        // Something the action never asked for.
        if let extra = left.keys.sorted().first { throw .badValue(TextLine.clean(extra, max: TextLine.maxName)) }
        let titled = titleParts.compactMap { if case .field(let name) = $0 { name } else { nil } }
        var order: [String] = []
        for name in titled + fields.map(\.name) where !order.contains(name) { order.append(name) }
        return order.compactMap { values[$0] }
    }

    /// The value as shown, whole; nil when it is outside `field`'s limits
    /// or holds something the person would not see.
    private static func text(_ json: SignedJSON, for field: Field) -> String? {
        switch (field.kind, json) {
        case (.pattern(let regex), .string(let value)):
            guard RunNames.isInput(value), matches(value, regex) else { return nil }
            return value
        case (.options(let options), .string(let value)):
            // By bytes: Swift's own `==` takes two spellings of é for one.
            return options.contains { $0.utf8.elementsEqual(value.utf8) } ? value : nil
        case (.int(let low, let high), .int(let value)):
            return (low...high).contains(value) ? value.formatted() : nil
        case (.bool, .bool(let value)):
            return value ? String(localized: "Yes", table: "Shared") : String(localized: "No", table: "Shared")
        default: return nil
        }
    }

    /// Whether `value` matches, within half a second: this engine backtracks,
    /// so one pattern and value made for it could hold Peel for hours. The
    /// runner's takes the same value in no time, so out of time is a no.
    private static func matches(_ value: String, _ regex: NSRegularExpression) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(500)
        var matched = false
        regex.enumerateMatches(in: value, options: .reportProgress, range: NSRange(value.startIndex..., in: value)) { match, _, stop in
            matched = match != nil
            if matched || ContinuousClock.now > deadline { stop.pointee = true }
        }
        return matched
    }

    /// What its steps do: the author's words, each beside the step's own name,
    /// which the runner holds them to. A step the author has no words for
    /// shows by its name, so none is hidden: only the runner knows which of
    /// them change something. So a new kind of server needs nothing new here.
    var effects: [String] {
        steps.filter { !Self.plainSteps.contains($0) }.map { step in does[step].map { "\($0) (\(step))" } ?? step }
    }

    /// The title before anyone asked for it: its values are yet to come.
    var openTitle: String {
        titleParts.map { if case .text(let text) = $0 { text } else { "…" } }.joined()
    }

    /// What the assistant needs to ask for it, and to say what it does.
    var json: SignedJSON {
        var json: [String: SignedJSON] = ["name": .string(name), "title": .string(openTitle),
                                          "input": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.json) }))]
        if level != .look { json["does"] = .array(effects.map(SignedJSON.string)) }
        return .object(json)
    }

    /// Its title, its steps by name and how often it runs, as one text.
    var bounds: String {
        ([openTitle] + steps + (every.map { [String(localized: "Every \($0) seconds", table: "Shared")] } ?? [])).joined(separator: "\n")
    }

    private enum Part: Equatable { case text(String), field(String) }

    /// The title as its text and `{field}`s; nil when a brace is anything
    /// but one of the action's own fields.
    private static func parts(of title: String, fields: Dictionary<String, SignedJSON>.Keys) -> [Part]? {
        var parts: [Part] = []
        var rest = title[...]
        while let match = rest.firstMatch(of: /\{([^{}]*)\}/) {
            guard fields.contains(String(match.1)) else { return nil }
            parts += [.text(String(rest[..<match.range.lowerBound])), .field(String(match.1))]
            rest = rest[match.range.upperBound...]
        }
        parts.append(.text(String(rest)))
        return parts.contains { if case .text(let text) = $0 { text.contains(/[{}]/) } else { false } } ? nil : parts
    }

    /// Letters that run right to left would move the words around them.
    private static func isolated(_ text: String) -> String {
        text.allSatisfy(\.isASCII) ? text : "\u{2068}\(text)\u{2069}"
    }

    /// The title with `values` in it, filled once: a value that itself reads
    /// `{field}` stays as it is.
    func title(with values: [RunReview.Value]) -> String {
        titleParts.map { part in
            switch part {
            case .text(let text): text
            case .field(let name): Self.isolated(values.first { $0.name == name }?.text ?? "")
            }
        }.joined()
    }
}

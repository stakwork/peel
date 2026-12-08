import Foundation
import Observation
import PeelCore
import PeelDiagnostics

/// A tribe's settings as typed into Create a tribe or Edit tribe, on the
/// Mac and the iPhone: prices in sats and the escrow time in hours, as
/// people think of them; `settings()` reads them back into msat and
/// milliseconds. A field still showing what the tribe had sends exactly
/// that, even where the shown text was rounded (an escrow time of 20
/// minutes).
public struct TribeSettingsDraft: Equatable {
    public var name = ""
    public var summary = ""
    /// The image's link, never shown: what the tribe has, or an upload.
    public var photoURL = ""
    public var priceToJoin = ""
    public var pricePerMessage = ""
    public var escrow = ""
    public var escrowHours = ""
    public var isPrivate = false
    public var unlisted = false
    /// Turned on, in the order they were.
    public var tags: [String] = []
    /// What the tribe had, so a field left as it was shown sends exactly that.
    public private(set) var original: TribeSettings?

    /// A new tribe's: nothing typed yet.
    public init() {}

    /// An edit's, from what the tribe has.
    public init(_ settings: TribeSettings) {
        name = settings.name
        summary = settings.summary ?? ""
        photoURL = settings.photoURL ?? ""
        priceToJoin = Sats.text(settings.priceToJoinMsat, unit: Sats.msatPerSat)
        pricePerMessage = Sats.text(settings.pricePerMessageMsat, unit: Sats.msatPerSat)
        escrow = Sats.text(settings.escrowMsat, unit: Sats.msatPerSat)
        escrowHours = Sats.text(settings.escrowMillis, unit: Sats.millisecondsPerHour)
        isPrivate = settings.isPrivate
        unlisted = settings.unlisted
        tags = settings.tags
        original = settings
    }

    /// The official apps' tags, and any other the tribe already has.
    public var tagChoices: [String] {
        TribeSettings.tagChoices + (original?.tags ?? []).filter { !TribeSettings.tagChoices.contains($0) }
    }

    /// What the typed fields are, for watching any change to them.
    public var typedFields: [String] { [name, photoURL, priceToJoin, pricePerMessage, escrow, escrowHours] }

    /// A field that can have its own problem, named as the engine's words name it.
    public enum Field: String, Sendable {
        case name, photo = "image", priceToJoin = "price to join", pricePerMessage = "price per message"
        case escrow, escrowHours = "escrow time"

        /// The field as a person reads it, in the sentence about its amount.
        public var label: String {
            switch self {
            case .name: String(localized: "name", table: "Shared")
            case .photo: String(localized: "image", table: "Shared")
            case .priceToJoin: String(localized: "price to join", table: "Shared")
            case .pricePerMessage: String(localized: "price per message", table: "Shared")
            case .escrow: String(localized: "escrow", table: "Shared")
            case .escrowHours: String(localized: "escrow time", table: "Shared")
            }
        }

        /// The field an engine refusal is about, if it is about one.
        public init?(_ failure: Engine.Failure) {
            switch failure {
            case .tribeNeedsName: self = .name
            case .tribeImageNotHTTPS: self = .photo
            default: return nil
            }
        }
    }

    /// What is wrong with one field, shown under it until a field changes.
    public struct FieldProblem: Error, Equatable {
        public let field: Field
        public let text: String

        public init(field: Field, text: String) {
            self.field = field
            self.text = text
        }
    }

    /// Why a save did not go: one field's problem, or the form's.
    public enum SaveProblem: Equatable {
        case field(FieldProblem)
        case form(String)
    }

    /// The settings to send. A number that does not parse is that field's
    /// problem (`FieldProblem`).
    public func settings() throws -> TribeSettings {
        func value(
            _ text: String, unit: UInt64, _ stored: KeyPath<TribeSettings, UInt64>, _ field: Field
        ) throws -> UInt64 {
            if let original, text == Sats.text(original[keyPath: stored], unit: unit) { return original[keyPath: stored] }
            do {
                return try Sats.parse(text, unit: unit, of: field.label)
            } catch {
                throw FieldProblem(field: field, text: PeelError.problem(error))
            }
        }
        return TribeSettings(
            name: name, summary: summary, photoURL: photoURL,
            pricePerMessageMsat: try value(pricePerMessage, unit: Sats.msatPerSat, \.pricePerMessageMsat, .pricePerMessage),
            priceToJoinMsat: try value(priceToJoin, unit: Sats.msatPerSat, \.priceToJoinMsat, .priceToJoin),
            escrowMsat: try value(escrow, unit: Sats.msatPerSat, \.escrowMsat, .escrow),
            escrowMillis: try value(escrowHours, unit: Sats.millisecondsPerHour, \.escrowMillis, .escrowHours),
            isPrivate: isPrivate, unlisted: unlisted, tags: tags
        )
    }

    /// Under the price to join and per message: what members actually pay,
    /// only when that is not the price typed ("Members pay 3 sats, the minimum.").
    /// Both, from one read of the fields.
    public var membersPay: (toJoin: String?, perMessage: String?) {
        let typed = try? settings()
        return (Self.membersPay(typed?.joinPrice), Self.membersPay(typed?.messagePrice))
    }

    private static func membersPay(_ price: TribePrice?) -> String? {
        guard let price, price.reason != nil else { return nil }
        return String(localized: "Members pay \(price.described).", table: "Shared")
    }

    /// A failed save in the form's words: a field's own problem under it,
    /// else the form's.
    public static func saveProblem(_ error: any Error, creating: Bool) -> SaveProblem {
        let couldNot = creating ? String(localized: "create the tribe", table: "Shared") : String(localized: "save the tribe", table: "Shared")
        // The kind only; a field's own problem is typed text's, never kept.
        Diagnostics.note(error: error)
        if let problem = error as? FieldProblem { return .field(problem) }
        if let failure = error as? Engine.Failure {
            if let field = Field(failure) { return .field(FieldProblem(field: field, text: PeelError.problem(failure))) }
            return .form(PeelError.problem(failure, couldNot: couldNot))
        }
        return .form(PeelError.problem(error, couldNot: couldNot))
    }
}

/// Join a tribe's lookup, on the Mac and the iPhone: the link typed or
/// scanned, then what the tribe is and costs once the tribes server
/// answers. A link edited during a lookup is looked up again, never shown
/// with the old answer; editing it clears what was shown.
@MainActor @Observable
public final class TribeLookup {
    public var link: String {
        didSet {
            guard link != oldValue else { return }
            info = nil
            problem = nil
        }
    }
    /// The tribe, once looked up (or as a link card read it).
    public private(set) var info: TribeInfo?
    public private(set) var lookingUp = false
    public private(set) var problem: String?

    public init(link: String = "", info: TribeInfo? = nil) {
        self.link = link
        self.info = info
    }

    /// Asks the tribes server about the link. Asked again while one runs
    /// (a link pasted or scanned meanwhile), the running one asks once more
    /// when it is done, for the link as it is then; an answer for a link
    /// edited since is dropped.
    public func lookUp(with model: AppModel) async {
        guard !lookingUp else {
            askAgain = true
            return
        }
        lookingUp = true
        defer { lookingUp = false }
        repeat {
            askAgain = false
            let looked = link
            guard !looked.trimmed.isEmpty else { return }
            do {
                let found = try await model.previewTribe(looked)
                if link == looked {
                    info = found
                    problem = nil
                }
            } catch {
                if link == looked { problem = PeelError.problem(error) }
            }
        } while askAgain
    }

    @ObservationIgnored private var askAgain = false

    /// Joins, paying only the price shown; `.busy` before a lookup.
    public func join(with model: AppModel, confirmedMsat: UInt64?) async -> PaymentOutcome {
        guard let info else { return .busy }
        return await model.joinTribe(link, agreedJoinMsat: info.joinAmountMsat, confirmedMsat: confirmedMsat)
    }
}

/// "How you appear in #tribe", on the Mac and the iPhone: a name and a
/// photo sent with your messages there in place of your account's, as the
/// official apps keep them. Save sends neither until it is asked.
@MainActor @Observable
public final class TribeIdentityDraft {
    public var alias = "" {
        didSet { if alias != oldValue { problem = nil } }
    }
    /// The tribe's own photo: nil while it uses the account's.
    public var photoURL: String?
    public var uploading = false
    public private(set) var saving = false
    public private(set) var problem: String?

    public init() {}

    /// Whether what is shown differs from what the tribe has.
    public func changed(from tribe: Tribe) -> Bool {
        alias.trimmed.nilIfEmpty != tribe.myAlias || photoURL != tribe.myPhotoURL
    }

    /// Back to what the tribe has.
    public func reset(to tribe: Tribe) {
        alias = tribe.myAlias ?? ""
        photoURL = tribe.myPhotoURL
        problem = nil
    }

    /// What members will read, only when it is not what was typed.
    public var note: String? { Tribe.aliasNote(alias) }

    /// A picture uploaded and shown, unsaved; its failure is the problem.
    public func upload(_ picture: () async throws -> String) async {
        uploading = true
        defer { uploading = false }
        do {
            photoURL = try await picture()
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "upload the photo", table: "Shared"))
        }
    }

    public func save(in tribe: Tribe, with model: AppModel) async {
        guard !saving, !uploading else { return }
        saving = true
        defer { saving = false }
        do {
            try await model.setTribeIdentity(tribe.pubkey, alias: alias, photoURL: photoURL)
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "save how you appear", table: "Shared"))
        }
    }
}

/// A tribe's Jamie row, on the Mac and the iPhone (docs/jamie-tribes.md):
/// which of the owner's linked Stadeum servers answers `@jamie` in the
/// tribe, or none, and whether Jamie knows who is speaking there. Where
/// Jamie is in is each box's to say, read through `Boxes`
/// (`AppModel.jamieChoices`), so the owner's devices agree; a pick adds or
/// removes at once (`AppModel.setJamie`, which marks Jamie once it is in),
/// and a refusal is said in place. Each other Jamie in the tribe is listed
/// under it with its own Remove (`AppModel.otherJamies`, `remove`).
@MainActor @Observable
public final class TribeJamiePicker {
    public private(set) var working = false
    public private(set) var problem: String?
    /// Why one of the tribe's other Jamies would not go (`remove`), said in
    /// place of what says they are there.
    public private(set) var removeProblem: String?

    public init() {}

    /// What the row says above `others`, the tribe's other Jamies
    /// (`AppModel.otherJamies`), which it lists under it, each with its own
    /// Remove; nil with none. Of one that carries the owner's mark: that
    /// another Jamie is there and answers too, or with no Jamie picked only
    /// where it is not from, since it may be one left behind or one the
    /// person added on their other device. Of ones that only share Jamie's
    /// name: that two members do, which is why one reads `_2`. Never that
    /// such a one is a Jamie, nor which to remove: it may be a person.
    public static func othersNote(_ others: [TribeMember], pick: JamieSource) -> String? {
        guard let other = others.first else { return nil }
        guard others.contains(where: \.seesSenders) else {
            let name = TextLine.clean(TribeMembers.plainAlias(other.alias), max: TextLine.maxName)
            return String(localized: "Two members here share the name \(name), so one shows as \(name)_2.", table: "Shared")
        }
        return pick == .noJamie
            ? String(localized: "Jamie is in this tribe from a server not linked here.", table: "Shared")
            : String(localized: "Another Jamie is in this tribe too, and each answers.", table: "Shared")
    }

    /// One other Jamie as the row lists it, so the owner sees which member
    /// its Remove takes out: its name as the tribe lists it, cleaned to one
    /// line, and the ends of its key, since two may share a name.
    public static func line(of other: TribeMember) -> String {
        let name = TextLine.clean(other.alias, max: TextLine.maxName)
        guard let key = other.pubkey, key.count > 12 else { return name }
        return "\(name) · \(key.prefix(6))…\(key.suffix(4))"
    }

    /// The owner's confirmed Remove on one other Jamie's line
    /// (`AppModel.removeOtherJamie`); one that would not go is said in place.
    public func remove(_ other: TribeMember, from tribe: Tribe, with model: AppModel) async {
        guard !working else { return }
        working = true
        removeProblem = nil
        defer { working = false }
        do {
            try await model.removeOtherJamie(other, from: tribe.pubkey)
        } catch {
            removeProblem = PeelError.noted(error, couldNot: String(localized: "remove \(TextLine.clean(other.alias, max: TextLine.maxName))", table: "Shared"))
        }
    }

    /// `id` picked (a `JamieSource.id`: a box's, or "" for No Jamie).
    /// Nothing to do when it is already all there is; a pick of what the
    /// row shows also takes out any other box that still has Jamie in the
    /// tribe.
    public func pick(_ id: String, for tribe: Tribe, with model: AppModel) async {
        let source = JamieSource(id: id)
        guard !working, let plan = model.jamieChoices.plan(source, in: tribe.pubkey),
              plan.add != nil || !plan.remove.isEmpty else { return }
        working = true
        problem = nil
        defer { working = false }
        do {
            try await model.setJamie(source, for: tribe)
        } catch let still as JamieStillIn {
            problem = PeelError.noted(still.error, couldNot: String(localized: "remove Jamie from \(still.name)", table: "Shared"))
        } catch {
            problem = PeelError.noted(error, couldNot: id.isEmpty ? String(localized: "remove Jamie", table: "Shared") : String(localized: "add Jamie", table: "Shared"))
        }
    }

    /// The line under the row: where Jamie answers `@jamie` from here, and
    /// whose access its turns use: the person asking, when the tribe tells
    /// Jamie who is speaking (`seesSenders`) and the box knows them, else
    /// the person who added it, or why the tribe does not tell it yet
    /// (`markNote`, `AppModel.jamieMarkNotes`); or what a pick does. Jamie
    /// itself always posts the reply.
    public static func helper(
        pick: JamieSource, in tribe: Tribe, choices: JamieChoices, seesSenders: Bool?, markNote: String?
    ) -> String {
        guard pick != .noJamie else {
            // A server linked with no Jamie to offer (its Sphinx host is not ready): nothing to pick yet.
            guard choices.options(for: tribe.pubkey).contains(where: { JamieSource(id: $0.id).isBox }) else {
                return String(localized: "None of your linked Stadeum servers has a Jamie for tribes yet.", table: "Shared")
            }
            return String(localized: "Pick one of your Stadeum servers: Jamie joins #\(tribe.displayName) and answers @jamie there from that server, using your access to it.", table: "Shared")
        }
        let org = choices.name(of: pick)
        guard seesSenders == true else {
            return markNote ?? String(localized: "Anyone in #\(tribe.displayName) can ask @jamie. Jamie answers from \(org), using your access to it.", table: "Shared")
        }
        return String(localized: "Jamie knows who is speaking here. Anyone in #\(tribe.displayName) can ask @jamie: someone in \(org) asks as themself, anyone else with your access.", table: "Shared")
    }
}

/// A chat's time zone switch and zone, on the Mac and the iPhone: whether
/// your offset goes with what you send there, and the zone it comes from
/// (nil: automatic). Set at once, put back if the change is refused.
@MainActor @Observable
public final class TimeZoneSharingSwitch {
    /// Nil until read.
    public private(set) var sharing: Bool?
    /// The zone chosen for the chat; nil is automatic.
    public private(set) var identifier: String?
    public private(set) var problem: String?

    public init() {}

    public func load(_ chat: String, with model: AppModel) async {
        sharing = await model.timeZoneSharing(in: chat)
        identifier = await model.chatTimeZone(in: chat)
    }

    public func setIdentifier(_ identifier: String?, in chat: String, with model: AppModel) async {
        let was = self.identifier
        self.identifier = identifier
        problem = nil
        do {
            try await model.setChatTimeZone(identifier, in: chat)
        } catch {
            self.identifier = was
            problem = PeelError.problem(error, couldNot: String(localized: "change the time zone", table: "Shared"))
        }
    }

    public func set(_ on: Bool, in chat: String, with model: AppModel) async {
        let was = sharing
        sharing = on
        problem = nil
        do {
            try await model.setTimeZoneSharing(on, in: chat)
        } catch {
            sharing = was
            problem = PeelError.problem(error, couldNot: String(localized: "change time zone sharing", table: "Shared"))
        }
    }
}

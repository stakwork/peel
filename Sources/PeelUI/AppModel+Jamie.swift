import Foundation
import PeelCore

/// Jamie in Sphinx tribes (docs/box-proposals.md): a tribe its owner added
/// Jamie to from one of the boxes Peel is linked to, whose own Jamie answers
/// there as people that box knows. The links are `Boxes`'; this is what the
/// account does around them.
extension AppModel {
    /// What a tribe's Jamie row offers and shows picked: each box Peel is
    /// linked to.
    public var jamieChoices: JamieChoices {
        JamieChoices(boxes: boxes.links, places: boxes.places,
                     failed: Set(boxes.placesProblems.keys.filter { boxes.places[$0] == nil }))
    }

    /// Why a box of a tribe's Jamie row has not said (left out of the row,
    /// which says so). Nil when every box has said or is being asked.
    public var jamieProblem: String? {
        boxes.links.lazy.compactMap { box in self.boxes.places[box.url] == nil ? self.boxes.placesProblems[box.url] : nil }.first
    }

    /// The box a tribe's Jamie row is still asking, by its name.
    public var jamieAskingBox: String? {
        boxes.links.first { boxes.places[$0.url] == nil && boxes.placesProblems[$0.url] == nil }?.title
    }

    /// Reads again what each box says of Jamie.
    public func readJamies() async {
        await boxes.readPlaces()
    }

    /// Puts Jamie in `tribe` from `source`, or with `.noJamie` takes it out,
    /// as `JamieChoices.plan` says: the new one first, so a refusal
    /// (someone else's link, a box not ready) leaves the old one answering,
    /// then every other source that has it. Adding marks Jamie to know who is speaking there once it is in
    /// (`markJamie`): part of the link, never a second step. Removing takes
    /// the mark off once the source has removed it (a refused removal
    /// leaves Jamie linked and marked), best effort and without waiting on
    /// the tribes server, which drops it with the member anyway once Jamie
    /// leaves. A mark missed here is put back at the next connection
    /// (`markLinkedJamies`). A throw is the source's refusal; a
    /// `JamieStillIn` is an old one that would not go after a new one came.
    public func setJamie(_ source: JamieSource, for tribe: Tribe) async throws {
        let choices = jamieChoices
        guard let plan = choices.plan(source, in: tribe.pubkey) else {
            throw PeelError(String(localized: "Peel is still asking where Jamie is.", table: "Shared"))
        }
        if let add = plan.add, let jamie = try await addJamie(add, to: tribe, choices) {
            markJamie(jamie, in: tribe.pubkey)
        }
        for old in plan.remove {
            do {
                if let unlinked = try await removeJamie(old, from: tribe, choices) {
                    // Off the list Peel holds too, which the rows read: the count, and whose Jamie is in.
                    knownMembers[tribe.pubkey]?.members.removeAll { $0.pubkey?.lowercased() == unlinked.lowercased() }
                    if let engine { try? await engine.stopShowingSenders(unlinked, in: tribe.pubkey) }
                }
            } catch {
                guard source != .noJamie else { throw error }
                throw JamieStillIn(name: choices.name(of: old), error: error)
            }
        }
    }

    /// Adds Jamie to `tribe` from a box: its Jamie's key, nil when the
    /// account closed meanwhile.
    private func addJamie(_ source: JamieSource, to tribe: Tribe, _ choices: JamieChoices) async throws -> String? {
        switch source {
        case .noJamie:
            return nil
        case .box(let url):
            guard let box = choices.box(url) else {
                throw PeelError(String(localized: "Peel is no longer linked to \(choices.name(of: source)).", table: "Shared"))
            }
            return try await boxes.addJamie(to: tribe, from: box)
        }
    }

    /// Takes Jamie from `source` out of `tribe`: its key when it was this
    /// person's to take out, the member whose mark goes with it.
    private func removeJamie(_ source: JamieSource, from tribe: Tribe, _ choices: JamieChoices) async throws -> String? {
        switch source {
        case .noJamie:
            return nil
        case .box(let url):
            guard let box = choices.box(url) else { return nil }
            return try await boxes.removeJamie(from: tribe.pubkey, on: box)
        }
    }

    /// The Sphinx key of the Jamie `tribe`'s row shows picked; nil with
    /// none, or before its source has said.
    func pickedJamie(in tribe: String) -> String? {
        let choices = jamieChoices
        return choices.pick(of: tribe).flatMap(choices.jamie(of:))
    }

    /// What a tribe's Jamie row says when Jamie is in it from more than one
    /// source (a move whose old one would not go, or both devices at once):
    /// each answers. Nil otherwise.
    public func jamieTwice(in tribe: String) -> String? {
        let choices = jamieChoices
        guard let linked = choices.linked(tribe), linked.count > 1 else { return nil }
        let names = linked.map(choices.name(of:)).formatted(.list(type: .and))
        return String(localized: "Jamie is in this tribe from \(names), and each answers. Pick one.", table: "Shared")
    }

    /// Whether Jamie knows who is speaking in `tribe` (`TribeMember.seesSenders`),
    /// as its owner's member list last said; nil while the tribe has no
    /// Jamie of the person's, or the list has no Jamie in it, confirmed
    /// (not joined yet, or not read).
    public func jamieSeesSenders(in tribe: String) -> Bool? {
        guard let jamie = pickedJamie(in: tribe), let member = knownMembers[tribe]?.member(jamie), !member.pending
        else { return nil }
        return member.seesSenders
    }

    /// What a tribe's Jamie row says when its tribes server does not answer
    /// the mark: one from before it does not know it. The link stands.
    static var sendersNotShown: String { String(localized: "This tribe's server can't tell Jamie who is speaking yet, so everyone here asks with your access.", table: "Shared") }

    /// As the account opens and on each connection, only while connected
    /// (the lists need it), one at a time (`JamieSweep`): each Jamie the
    /// person put in a tribe they own, from a box, marked to know who is speaking where the tribe's
    /// list says it is not (`Engine.markSenders`). Never a setting: a mark
    /// missed at linking (Jamie approved after its minute, a slow list) or
    /// lost (Jamie joined again) is put back at the next connection. One
    /// whose server did not answer is said in its Jamie row. The boxes are
    /// asked only when the account owns a tribe Jamie can be in.
    func markLinkedJamies() {
        guard let engine else { return }
        let connected = connection == .connected
        Task {
            guard let sweep = await jamieSweep.run(on: engine, connected: connected, jamies: {
                guard (try? engine.storage.tribes())?.contains(where: self.offersJamie(in:)) == true else { return [] }
                await self.boxes.readPlaces(ifOlderThan: 60)
                // One a link is marking now (`markJamie`) is its own: two at once would refuse each other.
                return JamieSweep.jamies(boxes: self.boxes.places.values)
                    .filter { !self.jamieApprovals.marking.contains("\($0.tribe.lowercased()) \($0.member)") }
            }), self.engine === engine else { return }
            for (tribe, members) in sweep.members {
                knownMembers[tribe] = members
                jamieMarkNotes[tribe] = nil
            }
            for tribe in sweep.silent { jamieMarkNotes[tribe] = Self.sendersNotShown }
        }
    }

    /// Marks `jamie` (its key) in `tribe` to know who is speaking once the tribes server
    /// lists it in (`Engine.showSendersOnceConfirmed`): Jamie joins a public
    /// tribe by itself a few seconds after the link, and a private one once
    /// approved (`checkJamie`). The list is asked for a minute at most, one
    /// look at a time per tribe. A tribes server that does not answer the
    /// mark cannot do it yet: said in the Jamie row (`jamieMarkNotes`); the
    /// link stands.
    func markJamie(_ jamie: String, in tribe: String) {
        let marking = "\(tribe.lowercased()) \(jamie)"
        guard let engine, tribes[tribe]?.canManage == true, jamieApprovals.marking.insert(marking).inserted else { return }
        Task {
            defer { jamieApprovals.marking.remove(marking) }
            do {
                guard let members = try await engine.showSendersOnceConfirmed(jamie, in: tribe, tries: 12, every: .seconds(5)),
                      self.engine === engine else { return }
                knownMembers[tribe] = members
                jamieMarkNotes[tribe] = nil
            } catch Engine.Failure.sendersNotShown {
                if self.engine === engine { jamieMarkNotes[tribe] = Self.sendersNotShown }
            } catch {
                if self.engine === engine { jamieMarkNotes[tribe] = PeelError.noted(error, couldNot: String(localized: "tell Jamie who is speaking", table: "Shared")) }
            }
        }
    }

    /// Whether `tribe`'s details offer its Jamie: to its owner, still in
    /// it, on a tribes server a box can name for Jamie to join.
    public func offersJamie(in tribe: Tribe) -> Bool {
        tribe.canManage && tribe.host != nil
    }

    /// A request to join a tribe this account owns: approved unasked when
    /// the person added Jamie on a box and the request is that Jamie's. The request names
    /// only an alias, so the tribes server's list of who waits is asked
    /// for Jamie's key (`Engine.approveWaitingMember`). A request that
    /// arrives while a check is under way is looked at again once it ends.
    func approveJamie(asking message: Message) {
        guard message.type == MessageType.memberRequest, !message.fromMe, !message.deleted,
              tribes[message.chat]?.canManage == true, !boxes.links.isEmpty else { return }
        let tribe = message.chat
        guard jamieApprovals.checking.insert(tribe).inserted else {
            jamieApprovals.again.insert(tribe)
            return
        }
        Task {
            repeat {
                jamieApprovals.again.remove(tribe)
                await checkJamie(in: tribe)
            } while jamieApprovals.again.contains(tribe)
            jamieApprovals.checking.remove(tribe)
        }
    }

    /// One look at `tribe`'s waiting members for the Jamies this person
    /// put there (`jamies(in:)`). The server may list a request a moment
    /// after it arrives, so each is asked for up to three times. Each
    /// approval goes once a session: another costs the tribe's price again.
    /// A request that arrives meanwhile is looked at after (`approveJamie`).
    private func checkJamie(in tribe: String) async {
        for jamie in await jamies(in: tribe) { await approve(jamie, in: tribe) }
    }

    /// The Jamies this person put in `tribe`: each box's added from this
    /// device this session (`Boxes.jamiesAdded`), never one a box's own list
    /// names.
    private func jamies(in tribe: String) async -> [JamieAccount] {
        boxes.jamiesAdded(in: tribe).map { JamieAccount(pubkey: $0, alias: "Jamie") }
    }

    /// Approves `jamie`'s waiting request to join `tribe`, found by its key
    /// (`Engine.approveWaitingMember`), then marks it to know who is speaking.
    private func approve(_ jamie: JamieAccount, in tribe: String) async {
        let approval = "\(tribe.lowercased()) \(jamie.pubkey)"
        guard !jamieApprovals.approved.contains(approval) else { return }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(5)) }
            guard let engine, tribes[tribe]?.canManage == true else { return }
            do {
                let approved = try await engine.approveWaitingMember(jamie.pubkey, in: tribe)
                // The request's row says it is being approved, in place of its buttons.
                await readJoinAnswers(from: engine)
                if approved {
                    jamieApprovals.approved.insert(approval)
                    // In now, or once the server has the approval: marked to know who is speaking.
                    markJamie(jamie.pubkey, in: tribe)
                    return
                }
            } catch Engine.Failure.alreadyAnswered {
                await readJoinAnswers(from: engine)
                return
            } catch {
                // An approval that did not go is no longer on its way: the row offers its buttons again.
                await readJoinAnswers(from: engine)
                // Still in Members to approve by hand.
                conversationNotices[tribe] = PeelError.noted(error, couldNot: String(localized: "approve \(jamie.alias)", table: "Shared"))
                return
            }
        }
    }
}

/// An old Jamie that would not go after a move brought the new one
/// (`AppModel.setJamie`): both answer in the tribe until it does.
public struct JamieStillIn: Error {
    /// The old source, as the person reads it.
    public let name: String
    public let error: any Error
}

/// What `AppModel.approveJamie` keeps for the session, by tribe.
struct JamieApprovals {
    /// Tribes a check is under way for.
    var checking: Set<String> = []
    /// Tribes a request arrived for during their check: looked at again.
    var again: Set<String> = []
    /// Approvals sent, as "<tribe> <Jamie's key>".
    var approved: Set<String> = []
    /// Marks under way (`markJamie`), as "<tribe> <Jamie's key>".
    var marking: Set<String> = []
}

/// The sweep that keeps each of the person's Jamies knowing who is speaking
/// (`AppModel.markLinkedJamies`), as the account opens and on each
/// connection: it runs only while connected (the tribes server's lists need
/// the connection), one at a time, and reads every list each time, so a
/// mark missed or lost since is put back.
@MainActor
final class JamieSweep {
    private var sweeping = false

    /// One sweep on `engine` (`Engine.markSenders`) over `jamies`, each
    /// Jamie's key and a tribe it is in. Nil when it did not run.
    func run(
        on engine: Engine, connected: Bool, jamies: () async -> [(member: String, tribe: String)]
    ) async -> Engine.SendersSweep? {
        guard connected, !sweeping else { return nil }
        sweeping = true
        defer { sweeping = false }
        let jamies = await jamies()
        guard !jamies.isEmpty else { return nil }
        return await engine.markSenders(jamies)
    }

    /// The Jamies the person put in tribes: each box's in each tribe the
    /// person added there (`BoxPlaces`).
    static func jamies(boxes: some Sequence<BoxPlaces>) -> [(member: String, tribe: String)] {
        boxes.flatMap { places in
            places.jamie.map { jamie in places.tribes.sorted().map { (member: jamie, tribe: $0) } } ?? []
        }
    }
}

/// A Jamie's Sphinx key and the name it goes by in a tribe's list.
struct JamieAccount: Equatable, Sendable {
    var pubkey: String
    var alias: String
}

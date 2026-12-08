import Foundation
import PeelCore

/// Jamie in Sphinx tribes (docs/jamie-tribes.md): a tribe its owner added
/// on one of the Stadeum servers Peel is linked to (a box), whose own Jamie
/// answers `@jamie` there, as the person asking when the tribe tells Jamie
/// who is speaking and the box knows them, else as the owner. The places
/// are `Boxes`'; this is what the account does around them.
extension AppModel {
    /// What a tribe's Jamie row offers and shows picked: each box Peel is linked to.
    public var jamieChoices: JamieChoices {
        JamieChoices(boxes: boxes.links, places: boxes.places,
                     failed: Set(boxes.placesProblems.keys.filter { boxes.places[$0] == nil }))
    }

    /// Why a source of a tribe's Jamie row has not said: a box whose read
    /// failed (left out of the row, which says so). Nil when every source has
    /// said or is being asked.
    public var jamieProblem: String? {
        boxes.links.lazy.compactMap { box in self.boxes.places[box.url] == nil ? self.boxes.placesProblems[box.url] : nil }.first
    }

    /// The box a tribe's Jamie row is still asking, by its name.
    public var jamieAskingBox: String? {
        boxes.links.first { boxes.places[$0.url] == nil && boxes.placesProblems[$0.url] == nil }?.title
    }

    /// Reads again what every linked server says of Jamie.
    public func readJamies() async {
        await boxes.readPlaces()
    }

    /// Puts Jamie in `tribe` from `source`, or with `.noJamie` takes it out,
    /// as `JamieChoices.plan` says: the new one first, so a refusal
    /// (someone else's place, a box not ready) leaves the old one answering,
    /// then every other box that has it. Adding marks Jamie to know who is
    /// speaking there once it is in (`markJamie`): part of the pick, never a
    /// second step. Removing takes the mark off once the box has removed it
    /// (a refused removal leaves Jamie in and marked), best effort and
    /// without waiting on the tribes server, which drops it with the member
    /// anyway once Jamie leaves. A mark missed here is put back at the next
    /// connection (`markLinkedJamies`). One being removed is leaving
    /// (`JamieApprovals.leaving`): its box tells it to go a moment after the
    /// removal, so for a minute it is the person's own on its way out, not
    /// another Jamie (`otherJamies`). Let go when the removal is refused.
    /// A throw is the box's refusal; a `JamieStillIn` is an old one that
    /// would not go after a new one came. Any other Jamie still in the
    /// tribe is the row's to say, never removed by a pick (`otherJamies`).
    public func setJamie(_ source: JamieSource, for tribe: Tribe) async throws {
        let choices = jamieChoices
        guard let plan = choices.plan(source, in: tribe.pubkey) else {
            throw PeelError(String(localized: "Peel is still asking where Jamie is.", table: "Shared"))
        }
        if let add = plan.add, let jamie = try await addJamie(add, to: tribe, choices) {
            jamieApprovals.leaving[JamieApprovals.key(tribe.pubkey, jamie)] = nil
            markJamie(jamie, in: tribe.pubkey)
        }
        for old in plan.remove {
            let leaving = choices.jamie(of: old).map { JamieApprovals.key(tribe.pubkey, $0) }
            if let leaving { jamieApprovals.leaving[leaving] = Date() }
            do {
                if let unlinked = try await removeJamie(old, from: tribe, choices) {
                    // Its minute runs from the box's answer, which a renewed token can hold up for longer than that.
                    if let leaving { jamieApprovals.leaving[leaving] = Date() }
                    // Off the list Peel holds too, which the rows read: the count, and whose Jamie is in.
                    knownMembers[tribe.pubkey]?.members.removeAll { $0.pubkey?.lowercased() == unlinked.lowercased() }
                    if let engine { try? await engine.stopShowingSenders(unlinked, in: tribe.pubkey) }
                } else if let leaving {
                    jamieApprovals.leaving[leaving] = nil
                }
            } catch {
                if let leaving { jamieApprovals.leaving[leaving] = nil }
                guard source != .noJamie else { throw error }
                throw JamieStillIn(name: choices.name(of: old), error: error)
            }
        }
    }

    // MARK: - One Jamie (docs/jamie-tribes.md)

    /// The other Jamies in `tribe`, beside those the person has there from
    /// the boxes linked on this device (`JamieChoices.otherJamies`), as its
    /// owner's member list last said: a member that carries the owner's
    /// mark, or one the tribe lists under the name of the person's Jamie,
    /// which makes one of the two read `Jamie_2` and, when both are Jamies,
    /// each answer `@jamie`. One is left behind when its leave never
    /// reached the tribe, or its server is no longer linked here (Hive,
    /// which Peel does not connect to; a box forgotten; a box whose Jamie
    /// has a new key). Never removed unasked: the row lists each one by
    /// name and key, for the owner to remove (`removeOtherJamie`).
    ///
    /// None unless Peel knows where every Jamie of the person's is: the
    /// kept links read, each linked box's last read answered (one that
    /// failed since may have changed), and each saying its places and its
    /// Jamie's key (`JamieChoices.otherJamies`). And never one the person
    /// took out here within the last minute, which is leaving
    /// (`JamieApprovals.isLeaving`).
    public func otherJamies(in tribe: String) -> [TribeMember] {
        guard tribes[tribe]?.canManage == true, boxes.readsLinks,
              boxes.links.allSatisfy({ boxes.placesProblems[$0.url] == nil }) else { return [] }
        return jamieChoices.otherJamies(in: tribe, members: knownMembers[tribe], owner: myPubkey).filter { member in
            member.pubkey.map { !jamieApprovals.isLeaving($0, in: tribe) } ?? false
        }
    }

    /// What a tribe's Jamie row says above the other Jamies it lists
    /// (`TribeJamiePicker.othersNote`); nil with none.
    public func otherJamiesNote(in tribe: String) -> String? {
        TribeJamiePicker.othersNote(otherJamies(in: tribe), pick: jamieChoices.pick(of: tribe) ?? .noJamie)
    }

    /// The owner removes `member`, one of `tribe`'s other Jamies
    /// (`otherJamies`), by the Remove on its own line in the Jamie row,
    /// which names it and asks first: as Members removes anyone
    /// (`Engine.kickMember`). The tribes server drops it, and its own
    /// service lets go of the tribe when it hears (a box drops the place,
    /// Hive the link). The Jamie that stays posts under its plain name
    /// from its next message.
    ///
    /// What the boxes and the tribe say is read again first, and only that
    /// member goes, and only while it still is another Jamie: one that
    /// left, or that a box now says is its own, is not removed. A throw is
    /// the list that could not be read, or the removal that could not be sent.
    public func removeOtherJamie(_ member: TribeMember, from tribe: String) async throws {
        guard let key = member.pubkey?.lowercased() else { return }
        await boxes.readPlaces()
        _ = try await tribeMembers(tribe)
        guard let still = otherJamies(in: tribe).first(where: { $0.pubkey?.lowercased() == key }) else { return }
        try await remove(still, from: tribe)
    }

    /// `member` removed from `tribe` by its owner, once: the tribes server
    /// counts a removal whether or not the member is still there, so only
    /// one on the list Peel holds goes, and one being removed is leaving
    /// for a minute (`JamieApprovals.leaving`, from before the removal is
    /// sent, so two clicks never both send it), as one its box was told to
    /// take out is. The removal is a message to the tribe, acted on a
    /// moment later: a list read meanwhile may still name it. One that
    /// could not be sent is no longer leaving.
    private func remove(_ member: TribeMember, from tribe: String) async throws {
        guard let key = member.pubkey, knownMembers[tribe]?.member(key) != nil,
              !jamieApprovals.isLeaving(key, in: tribe) else { return }
        let leaving = JamieApprovals.key(tribe, key)
        jamieApprovals.leaving[leaving] = Date()
        do {
            try await kick(key, from: tribe)
        } catch {
            jamieApprovals.leaving[leaving] = nil
            throw error
        }
        knownMembers[tribe]?.members.removeAll { $0.pubkey?.lowercased() == key.lowercased() }
    }

    /// Adds Jamie to `tribe` from a box: its Jamie's key, nil when the account
    /// closed meanwhile.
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

    /// On each connection, only while connected (the lists need it), one at
    /// a time (`JamieSweep`): each Jamie the person put in a tribe they own
    /// from a box, marked to know who is speaking where the tribe's list
    /// says it is not (`Engine.markSenders`). Never a setting: a mark missed
    /// at the pick (Jamie approved after its minute, a slow list) or lost
    /// (Jamie joined again) is put back at the next connection. One whose
    /// server did not answer is said in its Jamie row. The boxes are asked
    /// only when the account owns a tribe Jamie can be in. Each list read
    /// also says whether another Jamie is in the tribe (`sayOtherJamies`).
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
                sayOtherJamies(in: tribe)
            }
            for tribe in sweep.silent { jamieMarkNotes[tribe] = Self.sendersNotShown }
        }
    }

    /// Says above `tribe`'s composer that another Jamie is in it too
    /// (`otherJamiesNote`), once a session, and where its Remove is: its
    /// owner sees why `@jamie` is answered twice there. Only of one that
    /// carries the owner's mark: a member who merely shares Jamie's name
    /// may be a person, who stays, and is said in the tribe's details alone.
    private func sayOtherJamies(in tribe: String) {
        // Never over a notice already there (a send that failed): said at a later connection.
        guard conversationNotices[tribe] == nil, otherJamies(in: tribe).contains(where: \.seesSenders),
              let note = otherJamiesNote(in: tribe),
              jamieApprovals.saidOthers.insert(tribe.lowercased()).inserted else { return }
        conversationNotices[tribe] = note + " " + String(localized: "Remove it in the tribe's details.", table: "Shared")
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
    /// it, on a tribes server Jamie can join.
    public func offersJamie(in tribe: Tribe) -> Bool {
        tribe.canManage && tribe.host != nil
    }

    /// A request to join a tribe this account owns: approved unasked when
    /// the person added Jamie on a linked box and the request is that Jamie's.
    /// The request names only an alias, so the tribes server's list of who
    /// waits is asked for Jamie's key (`Engine.approveWaitingMember`). A
    /// request that arrives while a check is under way is looked at again
    /// once it ends.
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
    /// put there (`boxes.jamiesAdded`). The server may list a request a moment
    /// after it arrives, so each is asked for up to three times. Each
    /// approval goes once a session: another costs the tribe's price again.
    private func checkJamie(in tribe: String) async {
        for jamie in boxes.jamiesAdded(in: tribe) { await approve(jamie, in: tribe) }
    }

    /// Approves `jamie`'s waiting request to join `tribe`, found by its key
    /// (`Engine.approveWaitingMember`), then marks it to know who is speaking.
    private func approve(_ jamie: String, in tribe: String) async {
        let approval = "\(tribe.lowercased()) \(jamie)"
        guard !jamieApprovals.approved.contains(approval) else { return }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(5)) }
            guard let engine, tribes[tribe]?.canManage == true else { return }
            do {
                let approved = try await engine.approveWaitingMember(jamie, in: tribe)
                // The request's row says it is being approved, in place of its buttons.
                await readJoinAnswers(from: engine)
                if approved {
                    jamieApprovals.approved.insert(approval)
                    // In now, or once the server has the approval: marked to know who is speaking.
                    markJamie(jamie, in: tribe)
                    return
                }
            } catch Engine.Failure.alreadyAnswered {
                await readJoinAnswers(from: engine)
                return
            } catch {
                // An approval that did not go is no longer on its way: the row offers its buttons again.
                await readJoinAnswers(from: engine)
                // Still in Members to approve by hand.
                conversationNotices[tribe] = PeelError.noted(error, couldNot: String(localized: "approve Jamie", table: "Shared"))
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
    /// Jamies the person took out of a tribe here (`AppModel.setJamie`,
    /// `removeOtherJamie`), as `key` spells them, each with when: its box
    /// tells it to leave, or the tribes server drops it, a moment after.
    var leaving: [String: Date] = [:]
    /// How long a Jamie taken out has to leave before it is another Jamie in the tribe again.
    static let leaveTime: TimeInterval = 60
    /// Tribes whose other Jamies were said above the composer this session (`AppModel.sayOtherJamies`).
    var saidOthers: Set<String> = []

    /// A tribe and a Jamie's key in it, as `leaving` keeps them: without case.
    static func key(_ tribe: String, _ jamie: String) -> String {
        "\(tribe.lowercased()) \(jamie.lowercased())"
    }

    /// Whether the Jamie with key `jamie`, still on `tribe`'s list, is on
    /// its way out: the person took it out here within the last minute
    /// (`leaveTime`). Past that it did not leave, and is another Jamie in
    /// the tribe (`AppModel.otherJamies`).
    func isLeaving(_ jamie: String, in tribe: String, now: Date = Date()) -> Bool {
        guard let removed = leaving[Self.key(tribe, jamie)] else { return false }
        return (0..<Self.leaveTime).contains(now.timeIntervalSince(removed))
    }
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

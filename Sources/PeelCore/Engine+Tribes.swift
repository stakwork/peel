import Foundation
import PeelDiagnostics
import Sphinxrs

extension Engine {
    // MARK: - Tribes

    /// What the tribes server says about the tribe a link points to, so the
    /// price can be shown before joining.
    public func tribeInfo(link text: String) async throws -> TribeInfo {
        guard let link = TribeLink(text) else { throw Failure.invalidTribeLink }
        return try await lookUp(link).info
    }

    /// What a tribe linked in a message is, for its card: read only from the
    /// account's own tribes host (`isOwnTribeHost`), never from a host a
    /// message names. Nil for a link to any other host; Join's own lookup
    /// asks that one only when the person opens it.
    public func linkedTribeInfo(_ link: TribeLink) async throws -> TribeInfo? {
        guard isOwnTribeHost(link.host) else { return nil }
        return try await lookUp(link).info
    }

    /// The tribe a link points to, and the link to it now: an old link to a
    /// tribe that moved to a new key is followed there, once the core found
    /// the move signed by the old tribe key and the tribe-move key. For a
    /// tribe this account is in, the core takes the move (`takeMoveWhenCaughtUp`).
    private func lookUp(_ link: TribeLink) async throws -> (link: TribeLink, info: TribeInfo) {
        do {
            return (link, try await tribeInfo(link))
        } catch let moved as TribeInfo.Moved {
            let to = tribes[link.pubkey] == nil
                ? try? Sphinxrs.tribeMoveTo(state: StateCodec.encode(state), noticeJson: moved.notice)
                : await takeMoveWhenCaughtUp(moved, from: link.pubkey)
            guard let to, to != link.pubkey else { throw moved }
            let followed = TribeLink(pubkey: to, host: link.host)
            return (followed, try await tribeInfo(followed))
        }
    }

    private func tribeInfo(_ link: TribeLink) async throws -> TribeInfo {
        // Plain http to this Mac is for the local test stack: a link someone
        // sent cannot point an account on a real server at a local service.
        guard !TribeLink.isLoopback(link.host) || server.map({ ServerAddress.isLoopback(host: $0.host) }) == true else {
            throw PeelError(String(localized: "\(link.host) is not on the internet", table: "Shared"))
        }
        let info = try await TribeInfo.fetch(pubkey: link.pubkey, host: link.host)
        guard info.deleted != true else { throw Failure.tribeDeleted }
        return info
    }

    /// A move the registry told of is taken only once history is caught up
    /// and no restore runs: once the core takes it, it drops what the old
    /// key sent, and the history still to come has the tribe's messages
    /// from before the move, and the notice itself. Until then it waits
    /// (`takeWaitingMoves`, when history is caught up).
    func takeMoveWhenCaughtUp(_ moved: TribeInfo.Moved, from old: String) async -> String? {
        guard isCaughtUp, !restoring else {
            tribeWork.movesWaiting[old] = moved
            return nil
        }
        return await takeMove(moved)
    }

    /// History is caught up: the moves the registry told of meanwhile.
    func takeWaitingMoves() async {
        let waiting = tribeWork.movesWaiting
        tribeWork.movesWaiting = [:]
        for moved in waiting.values { await takeMove(moved) }
    }

    /// A tribe's registry answered for its old key with the notice of its
    /// move to a new key: the core checks both signatures and takes it, and
    /// `commit` files the chat under the new key. One refused (not signed
    /// by the tribe-move key the server named, or a tribe this account is
    /// not in) changes nothing. The key it moved to, once taken (and filed,
    /// even when its ack could not be sent).
    @discardableResult
    func takeMove(_ moved: TribeInfo.Moved) async -> String? {
        var taken: String?
        do {
            try await run { time, state in
                let result = try Sphinxrs.moveTribe(
                    seed: seed, uniqueTime: time, state: state, noticeJson: moved.notice, alias: alias)
                taken = result.tribeMoved.first?.to
                return result
            }
        } catch {
            Diagnostics.note(error: error)
        }
        return taken
    }

    /// Joins the tribe a `peel://tribe` (or old `sphinx.chat://?action=tribeV2`) link points to, paying
    /// its price to join (0 for a free tribe). The
    /// tribe is recorded before the join goes out, so the history it replays
    /// is filed under the tribe. Joining a tribe already joined does nothing.
    /// `agreedJoinMsat` is the price the person was shown; the join fails
    /// rather than pay anything else. A non-zero price goes through the usual
    /// balance and threshold checks (`checkPayment`): over the threshold it
    /// throws `needsConfirmation`, and the second call, with that amount as
    /// `confirmedMsat`, joins.
    @discardableResult
    public func joinTribe(
        link text: String, agreedJoinMsat: UInt64? = nil, confirmedMsat: UInt64? = nil
    ) async throws -> Tribe {
        guard let asked = TribeLink(text) else { throw Failure.invalidTribeLink }
        if let joined = tribes[asked.pubkey], joined.host != nil, Self.isJoined(joined) { return joined }
        // An old link to a tribe that moved is followed to its new key (`lookUp`).
        let (link, info) = try await lookUp(asked)
        // A member the owner declined or removed may ask again.
        if var joined = tribes[link.pubkey], Self.isJoined(joined) {
            // Found in history on another tribes server, so never looked up:
            // the link the person pasted says where it is listed.
            guard joined.host == nil else { return joined }
            joined.update(from: info, trustingPrivacy: isOwnTribeHost(link.host))
            joined.host = link.host
            try record(joined)
            return joined
        }
        if let agreedJoinMsat, info.joinAmountMsat != agreedJoinMsat {
            throw Failure.joinPriceChanged
        }
        if info.joinAmountMsat > 0 {
            try checkPayment(info.joinAmountMsat, .threshold(confirmedMsat))
        }
        // Offline, the core would take the join into its state and nothing would go.
        guard transport != nil else { throw Failure.notConnected }
        guard let routeHint = info.routeHint else { throw Failure.noRouteToTribe }
        let previous = tribes[link.pubkey]
        var tribe = previous ?? Tribe(pubkey: link.pubkey)
        tribe.update(from: info, trustingPrivacy: isOwnTribeHost(link.host))
        tribe.host = link.host
        tribe.left = false
        // A private tribe's owner must approve the request first. Asked as
        // the link's host says, wherever it is: only the time zone waits for
        // the account's own host to call a tribe private.
        let asksToJoin = info.isPrivate == true
        tribe.status = asksToJoin ? .pending : .active
        try record(tribe)
        do {
            try await run { time, state in
                try Sphinxrs.joinTribe(
                    seed: seed, uniqueTime: time, state: state, tribePubkey: tribe.pubkey, tribeRouteHint: routeHint,
                    alias: tribeAlias(alias), amtMsat: info.joinAmountMsat, isPrivate: asksToJoin
                )
            }
        } catch {
            try? record(previous, pubkey: tribe.pubkey)
            throw error
        }
        return tribe
    }

    private static func isJoined(_ tribe: Tribe) -> Bool {
        !tribe.left && (tribe.status == .active || tribe.status == .pending)
    }

    /// Tells the tribe this account is leaving, as the official apps do, and
    /// hides it. The tribes server keeps the member on its list, so what the
    /// tribe still sends is dropped. A tribe that never accepted this account,
    /// removed it or was deleted refuses messages, so it is only hidden. The
    /// owner cannot leave, only delete the tribe, as in the official apps.
    public func leaveTribe(_ pubkey: String) async throws {
        guard let joined = tribes[pubkey], !joined.left else { throw Failure.notInTribe }
        guard let exit = joined.exit else { throw Failure.ownerCannotLeave }
        var tribe = joined
        tribe.left = true
        try record(tribe)
        guard exit == .leave else { return }
        do {
            try await sendToTribe(joined, type: MessageType.groupLeave)
        } catch {
            try? record(joined)
            throw error
        }
    }

    /// A membership or owner message to a tribe: no text, the fields the
    /// official apps add, and the tribe's price per message, as they pay it.
    private func sendToTribe(_ tribe: Tribe, type: Int, fields: [String: String] = [:]) async throws {
        let body = try Self.json(fields.merging(["content": ""]) { field, _ in field })
        try await run { time, state in
            try Sphinxrs.send(
                seed: seed, uniqueTime: time, to: tribe.pubkey, msgType: UInt8(type), msgJson: body,
                state: state, myAlias: tribe.sentAlias(account: alias), myImg: tribe.sentPhoto(account: photoURL),
                amtMsat: tribe.messageAmountMsat,
                isTribe: true
            )
        }
    }

    /// A tribe this account owns and is still in.
    private func ownedTribe(_ pubkey: String) throws -> Tribe {
        guard let tribe = tribes[pubkey], tribe.canManage else { throw Failure.notTribeOwner }
        return tribe
    }

    /// Runs one change to a tribe this account owns (an update or the
    /// delete) with its registry host and the tribes server, one at a time
    /// per tribe: the server's reply names only the tribe, so a second change
    /// would take the first one's reply, and each would undo the other's fields.
    private func changeOwnedTribe<T>(
        _ pubkey: String, _ change: (_ tribe: Tribe, _ host: String, _ server: String) async throws -> T
    ) async throws -> T {
        let tribe = try ownedTribe(pubkey)
        guard let host = tribe.host else { throw Failure.noTribeServer }
        let server = try tribeServer()
        guard tribeWork.changing.insert(pubkey).inserted else {
            throw Failure.tribeChangeInProgress
        }
        defer { tribeWork.changing.remove(pubkey) }
        return try await change(tribe, host, server)
    }

    /// The owner approves or declines a request to join a private tribe. The
    /// answer names the request (`replyUuid`), as the official apps send it,
    /// and the member's key (`member`) when known, which the tribes server
    /// reads first. An approved member gets the recent history from the tribe.
    public func answerJoinRequest(in pubkey: String, _ request: JoinRequest, approve: Bool) async throws {
        var tribe = try ownedTribe(pubkey)
        var fields: [String: String] = [:]
        switch request {
        case .message(let uuid):
            fields["replyUuid"] = uuid
        case .member(let member, let alias):
            guard member.isPubkey else { throw Failure.notAMemberKey }
            // The request may not be stored, so the server's list must show
            // the member waiting; fetched when this session has none.
            if tribeWork.memberLists[pubkey] == nil {
                _ = try await tribeMembers(pubkey)
                tribe = try ownedTribe(pubkey)
            }
            guard tribeWork.memberLists[pubkey]?.pending.contains(where: { $0.pubkey == member }) == true else {
                throw Failure.memberNotWaiting
            }
            fields["member"] = member
            fields["replyUuid"] = try storage.joinRequest(in: pubkey, from: alias)
        }
        // Each answer costs the tribe's price; a request is answered once. Our
        // answer is stored only when the server echoes it, so until then the
        // request is held in `tribeWork.sentAnswers` and the member taken off the list.
        let replyUuid = fields["replyUuid"]
        if let replyUuid, try tribeWork.sentAnswers[replyUuid] != nil || storage.isAnswered(request: replyUuid, in: pubkey) {
            throw Failure.alreadyAnswered
        }
        if let replyUuid { tribeWork.sentAnswers[replyUuid] = approve }
        if let member = fields["member"] { tribeWork.memberLists[pubkey]?.pending.removeAll { $0.pubkey == member } }
        do {
            try await sendToTribe(tribe, type: approve ? MessageType.memberApprove : MessageType.memberReject, fields: fields)
        } catch {
            if let replyUuid { tribeWork.sentAnswers[replyUuid] = nil }
            if fields["member"] != nil { tribeWork.memberLists[pubkey] = nil }
            throw error
        }
    }

    /// The join requests answered this session, by the request's uuid, each
    /// with the answer sent (true to approve), whoever sent it: the owner,
    /// or Peel approving Jamie (`approveWaitingMember`). An answer is here
    /// from the moment it goes, before the tribe's copy of it is stored, so
    /// a request's row says it is being answered and offers no second one.
    public var joinAnswersSent: [String: Bool] { tribeWork.sentAnswers }

    /// The owner approves `member` (a key), if the tribes server lists them
    /// waiting to join private tribe `pubkey`: Jamie, in a tribe the owner
    /// added on a linked box (docs/jamie-tribes.md). The server's list is the one
    /// place a request names its key; the request itself carries an alias.
    /// False when they are not waiting.
    @discardableResult
    public func approveWaitingMember(_ member: String, in pubkey: String) async throws -> Bool {
        guard member.isPubkey else { throw Failure.notAMemberKey }
        _ = try ownedTribe(pubkey)
        let key = member.lowercased()
        guard let waiting = try await tribeMembers(pubkey).members.first(where: { $0.pending && $0.pubkey?.lowercased() == key }),
              let listed = waiting.pubkey else { return false }
        try await answerJoinRequest(in: pubkey, .member(pubkey: listed, alias: waiting.alias), approve: true)
        return true
    }

    /// The owner removes a member, named by the key on the owner's member
    /// list. The tribes server tells only that member and the owner, and
    /// refuses to remove the owner.
    public func kickMember(_ member: String, from pubkey: String) async throws {
        let tribe = try ownedTribe(pubkey)
        guard member.isPubkey else { throw Failure.notAMemberKey }
        try await sendToTribe(tribe, type: MessageType.groupKick, fields: ["member": member])
    }

    /// The owner deletes a tribe. The tribes server sends every member a
    /// delete message (type 22) from the tribe and drops it. The Mac app also
    /// sends its own type 22 first, but the command usually lands first and
    /// that payment then cannot be routed (the mixer answers "no root for
    /// scid"), so Peel sends only the command. The server's answer carries
    /// nothing a client can read, so the tribe is hidden here only once the
    /// registry stops listing it; until then the owner can try again.
    public func deleteTribe(_ pubkey: String) async throws {
        try await changeOwnedTribe(pubkey) { tribe, host, server in
            try await run { time, state in
                try Sphinxrs.deleteTribe(
                    seed: seed, uniqueTime: time, state: state, tribeServerPubkey: server, tribePubkey: pubkey
                )
            }
            // The registry is asked once a second: nothing here says when it changes.
            try await poll(timeout: .seconds(15), every: .seconds(1), failure: .tribeServerTimedOut) {
                await Self.isGone(pubkey, host: host) ? () : nil
            }
            var deleted = tribe
            deleted.left = true
            deleted.status = .deleted
            try record(deleted)
        }
    }

    /// Whether the registry has stopped serving a tribe (or says it is
    /// deleted). Any other failure, such as the network, counts as still there.
    private static func isGone(_ pubkey: String, host: String) async -> Bool {
        do {
            return try await TribeInfo.fetch(pubkey: pubkey, host: host).deleted == true
        } catch let error as TribeInfo.NotServed {
            return error.isGone
        } catch {
            return false
        }
    }

    /// What the tribe's registry says about it now, for its details: the
    /// owner, when it was made, its prices and member count. What
    /// changed is kept, as the background refresh keeps it. The owner's
    /// photo is the one they last posted with, when they have.
    public func tribeDetails(_ pubkey: String) async throws -> TribeDetails {
        guard let host = tribes[pubkey]?.host else { throw Failure.noTribeServer }
        let asked = ContinuousClock.now
        let info = try await TribeInfo.fetch(pubkey: pubkey, host: host)
        saveRecords([info], asked: asked)
        let owner = info.ownerAlias?.nilIfEmpty
        let photo = try owner.flatMap { owner in try storage.tribeSenders(pubkey).first { $0.alias == owner }?.photoURL }
        return TribeDetails(info: info, ownerPhotoURL: photo)
    }

    /// How this account appears in a tribe it is in: a name and an https
    /// photo sent with each message there from now on, in place of the
    /// account's, as the official apps send `my_alias` and `my_photo_url`.
    /// Empty or nil is the account's own. Kept on this Mac only, as theirs
    /// are; members see it on the next message, never on what was sent.
    @discardableResult
    public func setTribeIdentity(_ pubkey: String, alias: String?, photoURL: String?) throws -> Tribe {
        guard var tribe = tribes[pubkey], !tribe.left else { throw Failure.notInTribe }
        let photo = photoURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let photo, photo.httpsOnly == nil { throw Failure.photoNotHTTPS }
        tribe.myAlias = alias?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        tribe.myPhotoURL = photo
        try record(tribe)
        checkMentionsIfNeeded()
        return tribe
    }

    /// What a tribe this account owns is set to, to start an edit from.
    public func tribeSettings(_ pubkey: String) async throws -> TribeSettings {
        guard let host = try ownedTribe(pubkey).host else { throw Failure.noTribeServer }
        return try await TribeInfo.fetch(pubkey: pubkey, host: host).settings
    }

    /// Changes a tribe this account owns and waits for the tribes server to
    /// confirm. Members see the change the next time they look the tribe up.
    @discardableResult
    public func updateTribe(_ pubkey: String, settings: TribeSettings) async throws -> Tribe {
        try await updateRegistry(pubkey) { record in
            try settings.validated(currentImage: record["img"] as? String).fields(over: record)
        }
    }

    /// Pins one of a tribe's messages for every member, or unpins with nil.
    /// The owner can always pin; any confirmed active member can when
    /// `allowAnyonePin` is enabled on the tribe. Sends `TribeCmd::Pin` as an
    /// onion to the tribe's key (`Sphinxrs.pinMessageOnion`) so only `pin` is
    /// mutated without overwriting the full tribe record.
    public func pinMessage(_ uuid: String?, in pubkey: String) async throws {
        guard let tribe = tribes[pubkey], tribe.canPin else { throw Failure.notTribeOwner }
        // Every member must hold the message under the same uuid: the tribe's.
        if let uuid, try storage.message(uuid: uuid, in: pubkey)?.isPinnable != true {
            throw Failure.notPinnable
        }
        guard transport != nil else { throw Failure.notConnected }
        guard tribeWork.changing.insert(pubkey).inserted else {
            throw Failure.tribeChangeInProgress
        }
        defer { tribeWork.changing.remove(pubkey) }
        tribeWork.updated.remove(pubkey)
        try await run { time, state in
            try Sphinxrs.pinMessageOnion(
                seed: seed, uniqueTime: time, state: state,
                tribePubkey: pubkey, pin: uuid,
                amtMsat: 0, alias: tribe.sentAlias(account: alias)
            )
        }
        _ = try await poll(timeout: .seconds(15), failure: .tribeServerTimedOut) { tribeWork.updated.remove(pubkey) }
    }

    /// Sends the tribes server the tribe's whole record with `change` made to
    /// it: an update replaces the record, so the fields Peel does not edit
    /// go back as they were.
    @discardableResult
    private func updateRegistry(
        _ pubkey: String, _ change: ([String: Any]) throws -> [String: Any]
    ) async throws -> Tribe {
        try await changeOwnedTribe(pubkey) { tribe, host, server in
            let data = try await TribeInfo.record(pubkey: pubkey, host: host)
            guard let current = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  current["pubkey"] as? String == pubkey else {
                throw Failure.tribeServerMismatch
            }
            var fields = try change(current)
            fields["pubkey"] = pubkey
            if (fields["owner_alias"] as? String)?.isEmpty != false {
                fields["owner_alias"] = tribeAlias(alias)
            }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            tribeWork.updated.remove(pubkey)
            try await run { time, state in
                try Sphinxrs.updateTribe(
                    seed: seed, uniqueTime: time, state: state, tribeServerPubkey: server, tribeJson: json
                )
            }
            _ = try await poll(timeout: .seconds(15), failure: .tribeServerTimedOut) { tribeWork.updated.remove(pubkey) }
            return tribes[pubkey] ?? tribe
        }
    }

    /// Saves a tribe, or forgets it when nil, here and on disk.
    private func record(_ tribe: Tribe?, pubkey: String? = nil) throws {
        guard let pubkey = tribe?.pubkey ?? pubkey else { return }
        if let tribe { try storage.save([tribe]) } else { try storage.deleteTribe(pubkey) }
        tribes[pubkey] = tribe
    }

    /// The tribe's members. The tribes server gives the list only to the
    /// owner; anyone else gets the people seen posting.
    public func tribeMembers(_ pubkey: String) async throws -> TribeMembers {
        guard let tribe = tribes[pubkey], !tribe.left else { throw Failure.notInTribe }
        guard tribe.isOwner else { return TribeMembers(members: try storage.tribeSenders(pubkey), complete: false) }
        return try members(of: pubkey, from: try await memberList(pubkey))
    }

    /// The tribes server's list of `pubkey`'s members, asked for now: the
    /// owner's alone. Waited for `patience`, then `tribeServerTimedOut`.
    private func memberList(_ pubkey: String, patience: Duration = .seconds(15)) async throws -> TribeMembers.List {
        let server = try tribeServer()
        tribeWork.memberLists[pubkey] = nil
        try await run { time, state in
            try Sphinxrs.listTribeMembers(
                seed: seed, uniqueTime: time, state: state, tribeServerPubkey: server, tribePubkey: pubkey
            )
        }
        return try await poll(timeout: patience, failure: .tribeServerTimedOut) { tribeWork.memberLists[pubkey] }
    }

    /// The tribes server's list of `pubkey`'s members as the owner reads it,
    /// with each one's photo from what they posted (the list has none).
    private func members(of pubkey: String, from list: TribeMembers.List) throws -> TribeMembers {
        let photos = Dictionary(try storage.tribeSenders(pubkey).map { ($0.alias, $0.photoURL) }, uniquingKeysWith: { $1 })
        func members(_ entries: [TribeMembers.List.Entry], pending: Bool) -> [TribeMember] {
            entries.map {
                TribeMember(alias: $0.alias, photoURL: photos[$0.alias] ?? nil, pubkey: $0.pubkey, pending: pending,
                            seesSenders: $0.seesSenders)
            }
        }
        return TribeMembers(members: members(list.confirmed, pending: false) + members(list.pending, pending: true), complete: true)
    }

    /// The owner marks `member` (a key) of tribe `pubkey` to be told who
    /// sent each message there, or stops it (`on: false`): the tribes server
    /// then sends that member, and no one else, the sender's key after each
    /// message it forwards (`ShowSenders`, stakwork/sphinx
    /// docs/tribe-sender-identity.md). Jamie is the member a linking owner
    /// marks (docs/jamie-tribes.md, "Who is asking"). The server answers with
    /// its member list, which says it per member: the list once it does,
    /// waited for `patience`. A tribes server from before the command does
    /// not know it and answers nothing, as does one that will not take it
    /// (the member not in the tribe, commands off on its broker):
    /// `sendersNotShown`. The command goes under the tribe's change lock
    /// (`changeOwnedTribe`), its answer is waited for outside it, so an
    /// owner's edit in the meantime is not refused.
    @discardableResult
    public func showSenders(
        _ member: String, in pubkey: String, on: Bool, patience: Duration = .seconds(15)
    ) async throws -> TribeMembers {
        guard member.isPubkey else { throw Failure.notAMemberKey }
        let key = member.lowercased()
        try await changeOwnedTribe(pubkey) { _, _, server in try await sendShowSenders(key, in: pubkey, on: on, server: server) }
        // A list asked for meanwhile (`tribeMembers`) may answer first, from before the change.
        let list = try await poll(timeout: patience, failure: .sendersNotShown) {
            tribeWork.memberLists[pubkey].flatMap { $0.confirmed(key)?.seesSenders == on ? $0 : nil }
        }
        return try members(of: pubkey, from: list)
    }

    /// An unlink's half: `member` is no longer told who is speaking in
    /// `pubkey`, sent without waiting on the tribes server's answer.
    public func stopShowingSenders(_ member: String, in pubkey: String) async throws {
        guard member.isPubkey else { throw Failure.notAMemberKey }
        let key = member.lowercased()
        try await changeOwnedTribe(pubkey) { _, _, server in
            try await sendShowSenders(key, in: pubkey, on: false, server: server)
        }
    }

    private func sendShowSenders(_ key: String, in pubkey: String, on: Bool, server: String) async throws {
        tribeWork.memberLists[pubkey] = nil
        try await run { time, state in
            try Sphinxrs.showSenders(
                seed: seed, uniqueTime: time, state: state, tribeServerPubkey: server, tribePubkey: pubkey,
                memberPubkey: key, on: on
            )
        }
    }

    /// Marks each of `jamies`, a Jamie's key in a tribe this account owns,
    /// where the tribes server lists it in and not marked: Jamie knows who
    /// is speaking in every tribe it is in, never a setting
    /// (docs/jamie-tribes.md, "The mark"). Each: the tribe's member list,
    /// read once; Jamie confirmed and unmarked is marked (`showSenders`),
    /// marked already is left as it is. Not listed in yet (a private
    /// tribe's request waiting), a list that could not be read, or a tribes
    /// server that does not answer the mark (one from before it, `silent`):
    /// the next sweep asks again (`AppModel.markLinkedJamies`).
    public func markSenders(_ jamies: [(member: String, tribe: String)]) async -> SendersSweep {
        var sweep = SendersSweep()
        for (member, pubkey) in jamies where tribes[pubkey]?.canManage == true && tribes[pubkey]?.host != nil {
            do {
                guard let members = try await showSendersOnceConfirmed(member, in: pubkey, tries: 1, every: .zero,
                                                                       patience: Self.sweepPatience) else { continue }
                sweep.members[pubkey] = members
            } catch Failure.sendersNotShown {
                sweep.silent.append(pubkey)
            } catch {
                continue
            }
        }
        return sweep
    }

    /// How long `markSenders` waits for each answer: a tribes server from
    /// before `ShowSenders` answers it nothing, and each sweep would wait
    /// that out, tribe after tribe.
    static let sweepPatience: Duration = .seconds(3)

    /// What `markSenders` did, by tribe.
    public struct SendersSweep: Sendable, Equatable {
        /// The lists read, Jamie marked in them (now or already).
        public var members: [String: TribeMembers] = [:]
        /// The tribes whose server did not answer the mark.
        public var silent: [String] = []
    }

    /// Marks `member` (`showSenders`) once the tribes server lists it as a
    /// confirmed member of `pubkey`, asking for the list up to `tries` times,
    /// `every` apart: Jamie joins a public tribe by itself a few seconds
    /// after it is linked, and a private one once the owner approved it. A
    /// list that does not come within `patience` is tried again as an
    /// empty one is; only the last try's silence is thrown
    /// (`tribeServerTimedOut`). The list it is marked on; nil when it was
    /// not listed in time. One marked already is left as it is.
    public func showSendersOnceConfirmed(
        _ member: String, in pubkey: String, tries: Int, every: Duration, patience: Duration = .seconds(15)
    ) async throws -> TribeMembers? {
        guard member.isPubkey else { throw Failure.notAMemberKey }
        guard let tribe = tribes[pubkey], !tribe.left else { throw Failure.notInTribe }
        // Only the owner is given the list.
        guard tribe.isOwner else { return nil }
        let key = member.lowercased()
        for attempt in 0..<tries {
            if attempt > 0 { try await Task.sleep(for: every) }
            // The raw list: its photos are read once, for the list returned.
            let list: TribeMembers.List
            do {
                list = try await memberList(pubkey, patience: patience)
            } catch Failure.tribeServerTimedOut where attempt < tries - 1 {
                continue
            }
            guard let listed = list.confirmed(key) else { continue }
            guard listed.seesSenders else { return try await showSenders(key, in: pubkey, on: true, patience: patience) }
            return try members(of: pubkey, from: list)
        }
        return nil
    }

    /// Creates a tribe on the account's tribes server, owned by this account,
    /// and waits for the server to list it. Needs the tribes host recorded
    /// (from the config on signup or restore, or `--tribe-host`) so the new
    /// tribe has a link to share.
    @discardableResult
    public func createTribe(_ settings: TribeSettings) async throws -> Tribe {
        let new = try settings.validated()
        let server = try tribeServer()
        guard try storage.value(for: .tribeHost) != nil else { throw Failure.noTribeServer }
        let owned = Set(tribes.values.filter(\.isOwner).map(\.pubkey))
        var fields = try new.fields()
        fields["owner_alias"] = tribeAlias(alias)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        try await run { time, state in
            try Sphinxrs.createTribe(
                seed: seed, uniqueTime: time, state: state, tribeServerPubkey: server, tribeJson: json
            )
        }
        return try await poll(timeout: .seconds(15), failure: .tribeServerTimedOut) {
            tribes.values.first { $0.isOwner && !owned.contains($0.pubkey) && $0.name == new.name }
        }
    }

    /// A tribe this account is in but has no record of, as after a restore:
    /// a tribes server names its host on the joins it forwards, including our
    /// own join coming back. Only a core contact with no contact key can be a
    /// tribe (people always have one), and the host is kept only when it is
    /// the account's own tribes server, so a stranger cannot make Peel fetch
    /// from a host of their choosing.
    /// A chat the core holds a contact key for goes into `notTribes`, so it
    /// is looked up once per call.
    func discoveredTribe(
        _ message: Message, trustSender: Bool, state: [String: Data], notTribes: inout Set<String>
    ) throws -> Tribe? {
        // A person's chat first, and quietly: most messages are theirs.
        let isPerson = Self.isPerson(message.chat, in: state)
        if isPerson == true {
            notTribes.insert(message.chat)
            return nil
        }
        guard trustSender || message.fromMe else { return missed(.untrusted, message) }
        guard let host = message.senderInfo?.host?.nilIfEmpty else { return missed(.noHost, message) }
        guard isPerson != nil else { return missed(.unknownToCore, message) }
        let tribeHost = try storage.value(for: .tribeHost)
        return Tribe(pubkey: message.chat, host: host == tribeHost ? host : nil)
    }

    /// A chat not taken for a tribe, noted in the diagnostics (`tribeTrace`).
    private func missed(_ why: DiagnosticEvent.TribeMiss, _ message: Message) -> Tribe? {
        traceTribe(.notDiscovered, message, miss: why)
        return nil
    }

    /// What became of a tribe, or a message from one, in the diagnostics: the tribe by its tag, the
    /// message by its type, and whether it came while restoring. What every message of a tribe would repeat
    /// (held, dropped, not taken for one) once per tribe and run, so a restore does not fill the ring.
    func traceTribe(
        _ stage: DiagnosticEvent.TribeTraceStage, _ message: Message, miss: DiagnosticEvent.TribeMiss? = nil, status: Int? = nil
    ) {
        let repeats: Set<DiagnosticEvent.TribeTraceStage> = [.held, .droppedLeft, .unknownSigner, .notDiscovered]
        if repeats.contains(stage), !tracedTribes.insert("\(stage.rawValue) \(message.chat)").inserted { return }
        Diagnostics.recordTribeTrace(stage, tag: Diagnostics.tribeTag(message.chat), miss: miss, status: status,
                                     messageType: message.type, restoring: restoring, fromMe: message.fromMe)
    }

    /// Each stored tribe's membership, in the diagnostics (`tribeState`).
    func traceTribes() {
        for tribe in tribes.values.sorted(by: { $0.pubkey < $1.pubkey }) {
            Diagnostics.recordTribeState(tag: Diagnostics.tribeTag(tribe.pubkey), left: tribe.left, status: tribe.status.rawValue)
        }
    }

    /// The host of the tribe an unfiled copy names (`message(from:)`),
    /// when it may be one this account joined on another device: our own
    /// join, or the owner's approval naming us, as the official apps take a
    /// tribe from either. Only a tribe on our own tribes host
    /// (`isOwnTribeHost`), never a host the message chooses, nor a person's
    /// chat or one our registry already did not list. An approval is
    /// matched by the account's alias: one set for the tribe on the other
    /// device is not known here, so its approval is missed (the join of a
    /// public tribe is not).
    func tribeToConfirm(_ message: Message, state: [String: Data]) -> String? {
        guard let host = message.senderInfo?.host, isOwnTribeHost(host),
              !tribeWork.notListed.contains(message.chat), Self.isPerson(message.chat, in: state) != true else { return nil }
        if message.fromMe { return message.type == MessageType.groupJoin ? host : nil }
        guard message.type == MessageType.memberApprove, message.senderInfo?.role == 0,
              let named = message.senderAlias,
              approvalNamesUs(named, sent: Tribe(pubkey: message.chat).sentAlias(account: alias), echoed: [])
        else { return nil }
        return host
    }

    /// The chats held for a tribe to confirm (`TribeWork.held`).
    var heldChats: Set<String> { Set(tribeWork.held.keys) }

    /// Keeps what `commit` heard in tribes this device does not know yet
    /// (`TribeWork.held`), from the copy that names one to confirm (one with
    /// a `host`) on, within `heldTribes` (the oldest goes for a new one, so
    /// keys that are no tribes cannot keep a real one out) and `heldPerTribe`.
    func hold(_ heard: [(chat: String, msg: Msg, host: String?)]) {
        for (chat, msg, host) in heard {
            guard tribes[chat] == nil, host != nil || tribeWork.held[chat] != nil else { continue }
            if tribeWork.held[chat] == nil {
                if tribeWork.held.count >= Self.heldTribes, !tribeWork.heldOrder.isEmpty {
                    tribeWork.held[tribeWork.heldOrder.removeFirst()] = nil
                }
                tribeWork.heldOrder.append(chat)
            }
            var entry = tribeWork.held[chat] ?? HeldTribe()
            guard entry.msgs.count < Self.heldPerTribe else { continue }
            entry.msgs.append(msg)
            if let host { entry.host = host }
            tribeWork.held[chat] = entry
        }
    }

    /// Asks our own tribes registry about each held tribe with a host
    /// (`TribeWork.held`). One it lists, not deleted, is recorded (pending,
    /// with the registry's details) and what was held there is committed as
    /// if just heard, oldest first: our join makes it joined (and owned,
    /// with the owner's role), the approval naming us lets us in, our leave
    /// after it leaves, our posts are ours. Nothing is paid or sent. One the
    /// registry does not list (404) is dropped and never asked about again
    /// this session: anyone can sign a copy of ours (a replayed tag) or an
    /// approval, but only a tribe is listed there. Any other failure keeps
    /// it for the next try (another copy naming it, or the next connection).
    func confirmTribesInBackground() {
        _ = Self.background { [weak self] in await self?.confirmTribes() }
    }

    func confirmTribes(
        fetch: @Sendable (String, String) async throws -> TribeInfo = { try await TribeInfo.fetch(pubkey: $0, host: $1) }
    ) async {
        for (pubkey, entry) in tribeWork.held {
            guard let host = entry.host, !closed else { continue }
            guard tribes[pubkey] == nil else {
                await replayHeld(pubkey)
                continue
            }
            let info: TribeInfo
            do {
                info = try await fetch(pubkey, host)
            } catch let refused as TribeInfo.NotServed where refused.status == 404 {
                Diagnostics.recordTribeTrace(.notListed, tag: Diagnostics.tribeTag(pubkey))
                dropHeld(pubkey, notListed: true)
                continue
            } catch {
                // Kept for the next try: another copy with a host, or the next connection.
                Diagnostics.recordTribeTrace(.confirmFailed, tag: Diagnostics.tribeTag(pubkey))
                continue
            }
            // Heard meanwhile is held too; known meanwhile is filed as usual.
            guard let held = tribeWork.held[pubkey], tribes[pubkey] == nil, !closed else {
                await replayHeld(pubkey)
                continue
            }
            dropHeld(pubkey)
            guard info.deleted != true else {
                Diagnostics.recordTribeTrace(.registryDeleted, tag: Diagnostics.tribeTag(pubkey))
                dropHeld(pubkey, notListed: true)
                continue
            }
            var tribe = Tribe(pubkey: pubkey, host: host)
            tribe.update(from: info, trustingPrivacy: true)
            tribe.status = .pending
            Diagnostics.recordTribeTrace(.confirmed, tag: Diagnostics.tribeTag(pubkey))
            do {
                try record(tribe)
                tribeWork.readAt[pubkey] = .now
                try await replay(held.msgs)
            } catch {
                emit.yield(.coreError("saving tribes: \(PeelError.readable(error))"))
            }
        }
    }

    /// What was held in a tribe that became known meanwhile (joined here),
    /// stored as usual, without changing its membership: older than what
    /// this device did since, it must not undo it (a leave from before would
    /// hide a tribe just joined, and paid for, here). Stored all the same, so
    /// the tags of our joins and leaves there are held (`isReplay`). The
    /// owner's role on them is not taken either: a tribe joined here
    /// already knows whether we own it.
    private func replayHeld(_ pubkey: String) async {
        guard let held = tribeWork.held[pubkey] else { return }
        dropHeld(pubkey)
        do {
            try await replay(held.msgs, keepMembership: true)
        } catch {
            emit.yield(.coreError("saving tribes: \(PeelError.readable(error))"))
        }
    }

    /// Forgets what was held for `pubkey`; `notListed`, and our registry does
    /// not list it (at most `heldTribes` times 50 kept).
    private func dropHeld(_ pubkey: String, notListed: Bool = false) {
        tribeWork.held[pubkey] = nil
        tribeWork.heldOrder.removeAll { $0 == pubkey }
        guard notListed else { return }
        if tribeWork.notListed.count >= Self.heldTribes * 50 { tribeWork.notListed = [] }
        tribeWork.notListed.insert(pubkey)
    }

    /// Whether a copy the core calls ours by its tag is a member's replay of
    /// it. Our tag opens as ours whoever sends it (`dec_tag`), and a tribe
    /// forwards it to every member on each of our messages. A tag reaches
    /// them only after the tribe has forwarded our message to us too, and
    /// history comes oldest first, so the first copy with a tag is ours and
    /// a later one (another uuid, or the same at another server index) is
    /// a replay. Not always: a purchase or a join request goes to one
    /// member, a long message's earlier chunks carry tags we never store,
    /// and a fast member can race our own forward: open gaps, through which
    /// a member can still change our membership (`membership`). The member chooses the uuid
    /// bytes, hence `originalUuid`, and a chunk's uuid, so `original`
    /// counts only as our send not yet taken over, of the same type and
    /// words (`Storage.holdsTag`). `taken` holds the tags already taken in this
    /// core call, not yet stored. Checked before the copy names a tribe,
    /// changes our membership or aliases, or is stored. A person's chat is
    /// left to the signer check (`message(from:)`).
    func isReplay(
        _ message: Message, original: String?, state: [String: Data], taken: inout [String: String]
    ) throws -> Bool {
        guard message.fromMe, let tag = message.tag, Self.isPerson(message.chat, in: state) != true else { return false }
        // One delivery: its uuid at its server index (a chunked message's
        // uuid is the sender's own `chunk_id`, so a uuid alone is not one).
        let delivery = "\(message.uuid ?? "")@\(message.serverIndex.map(String.init) ?? "")"
        if let first = taken[tag] { return first != delivery }
        if try storage.holdsTag(tag, besides: message, takingOver: original) { return true }
        taken[tag] = delivery
        return false
    }

    /// What a tribe message says about this account's place in the tribe,
    /// or nil if nothing changes. Our own join or leave (replayed on a
    /// restore, or sent from another device of this account) says whether
    /// we are in it, as membership follows the account across devices: a
    /// member's replay of our tag is dropped before this (`isReplay`). Our
    /// own request counts only as sent from this device, which records it:
    /// the tribe forwards a request to the owner alone, so a copy reaches us
    /// only to forge our own tribe's status. The owner's answers reach a
    /// member from the tribe itself: a rejection or a removal, which the
    /// tribes server sends only to that member and the owner, and the
    /// tribe's deletion. Someone else's join never concerns us. The owner's
    /// approval goes to every member, naming the approved one by their alias
    /// in the tribe, so it lets us in only when it names us (`approvalNamesUs`:
    /// the alias we send, `sent`, and those the tribe `echoed`). That is how a
    /// restore (with no request in history) sees a declined or removed member
    /// who asked again and was approved, while another member's approval or
    /// join heard after our removal leaves us out. Names are all an approval
    /// carries (the server drops the member key), so this can miss: a member
    /// renamed between asking and the approval, restored before anything of
    /// theirs echoed the old name, stays out. A member who is out hears no
    /// approvals live, so a wrong match (another `name_2`) needs history
    /// replayed out of order. The tribes server marks what the owner sends with role 0, including
    /// the join it sends the owner on creation, so our own message with it
    /// says this account owns the tribe, as after a restore.
    /// A restore (`replaying`) leaves deleted tribes out, as the Mac app does
    /// (it restores only tribes the registry still serves); a deletion heard
    /// otherwise keeps its bar so the user sees what happened.
    /// The message types that can change a tribe's membership (`membership(after:)`), and a request.
    static let membershipTypes: Set<Int> = [
        MessageType.groupJoin, MessageType.groupLeave, MessageType.groupKick, MessageType.memberRequest,
        MessageType.memberApprove, MessageType.memberReject, MessageType.tribeDelete,
    ]

    static func membership(
        after message: Message, in tribe: Tribe, sent: String, echoed: Set<String>, replaying: Bool
    ) -> Tribe? {
        var changed = tribe
        if message.fromMe {
            if message.senderInfo?.role == 0 { changed.isOwner = true }
            // Our own request is recorded when sent (`joinTribe`); a copy
            // that arrives is a member's, with our tag.
            switch message.type {
            case MessageType.groupJoin: changed.left = false; changed.status = .active
            case MessageType.groupLeave: changed.left = true
            default: break
            }
        } else if [MessageType.tribeDelete, MessageType.groupKick, MessageType.memberReject, MessageType.memberApprove]
                    .contains(message.type), message.senderInfo?.role != 0 {
            // The owner's decisions carry the owner's role; the tribes server
            // already refuses them from anyone else, and this does not rely on it.
            return nil
        } else if message.type == MessageType.tribeDelete {
            // Only the owner can delete, so this is true for the owner too.
            changed.status = .deleted
            if replaying { changed.left = true }
        } else if !tribe.isOwner {
            switch message.type {
            case MessageType.memberApprove:
                if let alias = message.senderAlias, approvalNamesUs(alias, sent: sent, echoed: echoed),
                   [.pending, .rejected, .removed].contains(tribe.status) {
                    changed.status = .active
                }
                // Left, then asked to join again: the owner's approval is the latest word. It comes
                // only to the member it lets in (whose alias there may be one set on another device),
                // and a private tribe's request never comes back, so it is our way back in.
                if tribe.left, tribe.status != .deleted {
                    changed.left = false
                    changed.status = .active
                }
            case MessageType.memberReject: changed.status = .rejected
            case MessageType.groupKick: changed.status = .removed
            default: break
            }
        }
        return changed == tribe ? nil : changed
    }

    /// Whether the core holds a contact key for `pubkey`: people always have
    /// one, tribes never. Nil when the core has no such contact.
    static func isPerson(_ pubkey: String, in state: [String: Data]) -> Bool? {
        contact(pubkey, in: state).map { $0.contactKey != nil }
    }

    /// The core's record of `pubkey`, read from its `c/` entry alone (all
    /// `get_contact` reads), so a lookup never encodes the whole state.
    static func contact(_ pubkey: String, in state: [String: Data]) -> Contact? {
        let key = "c/\(pubkey)"
        guard let entry = state[key],
              let json = try? Sphinxrs.getContact(state: StateCodec.encode([key: entry]), pubkey: pubkey) else { return nil }
        return JSON.decode(Contact.self, from: json)
    }

    private func tribeServer() throws -> String {
        guard let server = try? Sphinxrs.getDefaultTribeServer(state: StateCodec.encode(state)), !server.isEmpty else {
            throw Failure.noTribeServer
        }
        return server
    }

    /// An account made without the tribes host (the config could not be read
    /// at signup, or made before Peel kept it) takes it from the public config.
    /// Never from a joined link, which anyone can write.
    private func recordConfiguredTribeHost() async {
        guard (try? storage.value(for: .tribeHost)) == nil, let server, !ServerAddress.isLoopback(host: server.host),
              let host = try? await ServerConfig.fetch(network: network).usableTribeHost else { return }
        try? setTribeHost(host)
    }

    /// Runs `refreshTribes` in the background. A call while it runs makes it
    /// go round once more instead of starting a second one; `disconnect` cancels it.
    func refreshTribesInBackground() {
        tribeWork.needsRefresh = true
        startTribeRefresh()
    }

    /// Queues specific joined tribes for the background registry refresh.
    /// Repeated signals coalesce into `tribeWork.toRecheck` with at most one
    /// refresh task in flight.
    func refreshTribesInBackground(_ pubkeys: Set<String>) {
        guard !pubkeys.isEmpty else { return }
        tribeWork.toRecheck.formUnion(pubkeys)
        startTribeRefresh()
    }

    private func startTribeRefresh() {
        guard !closed, tribeWork.refresh == nil else { return }
        tribeWork.refresh = Self.background { [weak self] in
            await self?.recordConfiguredTribeHost()
            await self?.refreshTribes()
        }
    }

    /// Whether `host` is the account's own tribes host (`tribeHost`), the
    /// one registry whose "private" counts (`Tribe.update(from:trustingPrivacy:)`).
    /// No host recorded, or one that cannot be read, trusts none.
    func isOwnTribeHost(_ host: String?) -> Bool {
        guard let host, let own = try? storage.value(for: .tribeHost) else { return false }
        return host.caseInsensitiveCompare(own) == .orderedSame
    }

    /// A joined tribe as its registry record now says, if that changes it.
    /// The record was read from the tribe's stored `host`.
    private func merged(_ info: TribeInfo) -> Tribe? {
        guard var current = tribes[info.pubkey], !current.left else { return nil }
        current.update(from: info, trustingPrivacy: isOwnTribeHost(current.host))
        return current == tribes[info.pubkey] ? nil : current
    }

    /// Takes the registry's current name, photo, pin and prices for each joined
    /// tribe (or only those in `tribeWork.toRecheck` plus `pubkeys`), a few at
    /// a time, and saves what changed in one write. Failures leave what is stored.
    func refreshTribes(
        _ pubkeys: Set<String> = [],
        fetch: @Sendable @escaping (String, String) async throws -> TribeInfo = { try await TribeInfo.fetch(pubkey: $0, host: $1) }
    ) async {
        tribeWork.toRecheck.formUnion(pubkeys)
        while tribeWork.needsRefresh || !tribeWork.toRecheck.isEmpty, !Task.isCancelled {
            let all = tribeWork.needsRefresh, only = tribeWork.toRecheck
            tribeWork.needsRefresh = false
            tribeWork.toRecheck = []
            let joined = tribes.values.compactMap { tribe in
                tribe.left || !(all || only.contains(tribe.pubkey)) ? nil : tribe.host.map { (tribe.pubkey, $0) }
            }
            let asked = ContinuousClock.now
            let (infos, moves) = await withTaskGroup(of: (String, Result<TribeInfo, any Error>).self) { group in
                var pending = joined[...]
                func addNext() {
                    guard !Task.isCancelled, let (pubkey, host) = pending.popFirst() else { return }
                    group.addTask {
                        do { return (pubkey, .success(try await fetch(pubkey, host))) } catch { return (pubkey, .failure(error)) }
                    }
                }
                for _ in 0..<4 { addNext() }
                var infos: [TribeInfo] = []
                var moves: [(String, TribeInfo.Moved)] = []
                while let (pubkey, result) = await group.next() {
                    switch result {
                    case .success(let info): infos.append(info)
                    case .failure(let moved as TribeInfo.Moved): moves.append((pubkey, moved))
                    case .failure: break
                    }
                    addNext()
                }
                return (infos, moves)
            }
            // Moved to a new key: the core takes each move, and the new key's
            // record comes with the next round.
            for (old, moved) in moves { _ = await takeMoveWhenCaughtUp(moved, from: old) }
            guard !Task.isCancelled else { break }
            saveRecords(infos, asked: asked)
        }
        // A cancelled refresh has already been replaced or stopped.
        if !Task.isCancelled { tribeWork.refresh = nil }
    }

    /// Saves what registry answers change in joined tribes, in one write,
    /// and notes when each answered tribe was asked (`tribeWork.readAt`).
    func saveRecords(_ infos: [TribeInfo], asked: ContinuousClock.Instant) {
        for info in infos { tribeWork.readAt[info.pubkey] = asked }
        let changed = infos.compactMap(merged)
        do {
            try storage.save(changed)
            for tribe in changed { tribes[tribe.pubkey] = tribe }
        } catch {
            emit.yield(.coreError("saving tribes: \(PeelError.readable(error))"))
        }
    }

    /// After a send that carried the offset to a tribe, or was held to a price
    /// (`priceAtMost`): queues its record for the background refresh when the
    /// last one read this session is older than `tribeRecheck`, so a tribe made
    /// public soon stops getting it (design README, "Time zones"), and a new
    /// price is soon known. The send never waits. True when queued.
    @discardableResult
    func recheckIfStale(_ pubkey: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard tribeWork.readAt[pubkey].map({ now - $0 > Self.tribeRecheck }) ?? true,
              !tribeWork.toRecheck.contains(pubkey) else { return false }
        tribeWork.toRecheck.insert(pubkey)
        startTribeRefresh()
        return true
    }
}

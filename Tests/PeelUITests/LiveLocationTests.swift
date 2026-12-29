import Foundation
import os
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// A live location share sends by itself for up to eight hours, on one yes to
/// what each message costs (`AppModel.sendLiveLocationEvent`).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct LiveLocationTests {
    private let profile = TempProfile()
    private let friend = keyG, tribe = key2G
    private let update = LocationPayload.liveUpdate(id: "s1", lat: 53.35, lng: -6.26, ts: 2_000, seq: 1)
    /// What each message published pays, in msat: the end of its topic, `…/send/<hash>/<key>/5000`.
    private let paid = OSAllocatedUnfairLock(initialState: [Int]())
    /// While set, no message leaves this device.
    private let down = OSAllocatedUnfairLock(initialState: false)

    /// A connected account in `tribe`, at 5 sats a message, with `friend` as a contact.
    private func withModel(_ body: (AppModel, Engine) async throws -> Void) async throws {
        var setup = Storage.Commit()
        setup.settings[.balanceMsat] = "1000000"
        let storage = try registeredStorage(profile, contact: friend, setup)
        try storage.save([Tribe(pubkey: tribe, name: "Walkers", pricePerMessageMsat: 5_000, isPrivate: true)])
        var joined = Storage.Commit()
        joined.state = coreContact(tribe, contactKey: nil, index: 2)
        joined.messages = [(.fixture(uuid: uuid(1), serverIndex: 1, chat: tribe), false, nil)]
        _ = try storage.apply(joined)
        let engine = try testEngine(storage)
        let model = AppModel(platform: .stub(), profile: Profile(developmentAt: profile.url))
        let transport = Transport(publishing: { [paid, down] topic, _ in
            let parts = topic.split(separator: "/")
            guard parts.contains("send") else { return }
            if down.withLock({ $0 }) { throw Engine.Failure.notConnected }
            paid.withLock { $0.append(parts.last.flatMap { Int($0) } ?? 0) }
        })
        do {
            await Engine.$connectingForTesting.withValue(transport) { await model.attach(engine) }
            while model.connection != .connected || model.conversations.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            model.myAlias = "me"
            try await body(model, engine)
        } catch {
            // Closed whatever happened: mqtt-nio requires it before its client is freed.
            await engine.close()
            throw error
        }
        await engine.close()
    }

    private func charge(_ msat: Int, escrow: Int = 0, _ engine: Engine) async throws {
        let record = try #require(JSON.decode(
            TribeInfo.self, from: #"{"pubkey":"\#(tribe)","name":"Walkers","price_per_message":\#(msat),"escrow_amount":\#(escrow)}"#))
        await engine.saveRecords([record], asked: .now)
    }

    @Test func noMessageOfAShareCostsMoreThanWasAgreed() async throws {
        let start = LocationPayload.liveStart(id: "s2", lat: 53.35, lng: -6.26, ts: 4_000, expiresAt: 904_000, seq: 0)
        try await withModel { model, engine in
            try await model.sendLiveLocationEvent(update, to: tribe, priceAtMost: 5_000)
            // A price or an escrow raised by a msat; its stop costs the same, so it is held to the price too.
            for (price, escrow) in [(5_001, 0), (5_000, 1)] {
                try await charge(price, escrow: escrow, engine)
                for event in [update, .liveStop(id: "s1", ts: 3_000, seq: 2)] {
                    await #expect(throws: Engine.Failure.tribePriceRose(boost: false)) {
                        try await model.sendLiveLocationEvent(event, to: tribe, priceAtMost: 5_000)
                    }
                }
                #expect(await !model.sendLocation(start, from: .chat(tribe), priceAtMost: 5_000))
            }
            #expect(paid.withLock { $0 } == [5_000])
            // The new price agreed to, and a lower one, which is what it pays.
            #expect(await model.sendLocation(start, from: .chat(tribe), priceAtMost: 5_001))
            try await charge(4_000, engine)
            try await model.sendLiveLocationEvent(update, to: tribe, priceAtMost: 5_001)
            #expect(paid.withLock { $0 } == [5_000, 5_001, 4_000])
        }
    }

    /// The core sends a longer message in parts, and each pays the price: a
    /// start goes in one, also as a reply, with a photo and the time zone.
    @Test func aSharesStartPaysOnce() async throws {
        try await withModel { model, engine in
            try await engine.setAlias("Alexandra Montgomery")
            try await engine.setPhotoURL("https://memes.sphinx.chat/public/\(String(repeating: "a", count: 44))=")
            model.replyTargets[.chat(tribe)] = try await engine.storage.message(uuid: uuid(1), in: tribe)
            let start = LocationPayload.liveStart(
                id: UUID().uuidString, lat: -53.349_812_345_678_91, lng: -106.260_312_345_678_9, accuracy: 14.316_549_123_456_7,
                expiresAt: Date.now.millisecondsSince1970 + 3_600_000)
            #expect(await model.sendLocation(start, from: .chat(tribe), priceAtMost: 5_000))
            #expect(paid.withLock { $0 } == [5_000])
        }
    }

    /// A start that never left a tribe starts nothing and leaves nothing, so the share pays for no
    /// update that nobody can place; a direct message's stays, sent again once there is a connection.
    @Test func aStartThatNeverLeftATribeStartsNothing() async throws {
        let start = LocationPayload.liveStart(id: "s2", lat: 53.35, lng: -6.26, ts: 4_000, expiresAt: 904_000, seq: 0)
        try await withModel { model, engine in
            down.withLock { $0 = true }
            #expect(await !model.sendLocation(start, from: .chat(tribe), priceAtMost: 5_000))
            #expect(model.conversationNotices[tribe] == "Could not send. Not connected to the server.")
            #expect(await model.sendLocation(start, from: .chat(friend), priceAtMost: 0))
            let kept: [String] = try rows(profile, "SELECT chat, status FROM message WHERE fromMe = 1").flatMap { [$0["chat"], $0["status"]] }
            #expect(kept == [friend, "FAILED"])
        }
    }

    /// A direct message costs nothing, and is all that a share agreed to at no price may send.
    @Test func aShareAgreedToAtNoPricePaysNothing() async throws {
        try await withModel { model, _ in
            try await model.sendLiveLocationEvent(update, to: friend, priceAtMost: 0)
            await #expect(throws: Engine.Failure.tribePriceRose(boost: false)) {
                try await model.sendLiveLocationEvent(update, to: tribe, priceAtMost: 0)
            }
            #expect(paid.withLock { $0 } == [0])
        }
    }

    /// A share ends with its chat: nothing goes once it ended, or where this
    /// account no longer writes, so being let back in starts nothing again.
    @Test func aShareEndsWithItsChat() async throws {
        try await withModel { model, engine in
            // One that waited for a connection is asked about once there is one.
            let transport = try #require(await engine.transport)
            var askedAs: Engine.ConnectionState?
            try await Engine.$connectingForTesting.withValue(Transport(publishing: { _, _ in })) {
                await engine.dropOnPurpose(transport, reason: .pathChange, retryAt: 9)
                while model.connection == .connected { try await Task.sleep(for: .milliseconds(10)) }
                try await model.sendLiveLocationEvent(update, to: tribe, priceAtMost: 5_000) {
                    askedAs = model.connection
                    return false
                }
            }
            #expect(askedAs == .connected)
            #expect(paid.withLock { $0 }.isEmpty)
            #expect(model.takesMessages(in: friend) && model.takesMessages(in: tribe))

            // Removed from the tribe, it stays listed; left, or with its contact deleted, a chat goes.
            var removed = try #require(model.tribes[tribe])
            removed.status = .removed
            try engine.storage.save([removed])
            while model.tribes[tribe]?.status != .removed { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.conversations.contains { $0.chat == tribe } && !model.takesMessages(in: tribe))
            _ = try engine.storage.deleteContact(friend)
            while model.conversations.contains(where: { $0.chat == friend }) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.takesMessages(in: friend))
        }
    }
}

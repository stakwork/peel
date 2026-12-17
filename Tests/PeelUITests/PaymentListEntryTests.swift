import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// Daily summarization of 3-sat message fees in the Payments list.
struct PaymentListEntryTests {
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// Milliseconds since 1970 for a UTC date and time.
    private static func ts(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Int64 {
        let components = DateComponents(timeZone: utc.timeZone, year: year, month: month, day: day, hour: hour, minute: minute)
        return Int64(utc.date(from: components)!.timeIntervalSince1970 * 1_000)
    }

    private static func fee(
        _ id: String,
        at timestamp: Int64,
        incoming: Bool = false,
        msat: Int64 = 3_000,
        status: PaymentItem.Status = .complete,
        tribe: String = "stadeum",
        messageType: Int = MessageType.text
    ) -> PaymentItem {
        PaymentItem(
            id: id,
            kind: .messageFee,
            incoming: incoming,
            amountMsat: msat,
            timestamp: timestamp,
            status: status,
            chat: "02tribe",
            chatName: tribe,
            isTribe: true,
            message: .fixture(uuid: id, type: messageType, chat: "02tribe", fromMe: !incoming, timestamp: timestamp)
        )
    }

    private static func payment(_ id: String, at timestamp: Int64, incoming: Bool = false, msat: Int64 = 50_000) -> PaymentItem {
        PaymentItem(
            id: id,
            kind: .payment,
            incoming: incoming,
            amountMsat: msat,
            timestamp: timestamp,
            status: .complete
        )
    }

    @Test func summarizesOutgoingThreeSatFeesIntoOneRowPerDay() throws {
        let items = [
            Self.payment("p1", at: Self.ts(2026, 12, 17, 10, 0), incoming: true, msat: 100_000),
            Self.fee("f1", at: Self.ts(2026, 12, 16, 21, 10), tribe: "Sphinx & Stak"),
            Self.fee("f2", at: Self.ts(2026, 12, 16, 21, 5), tribe: "Sphinx & Stak"),
            Self.payment("p2", at: Self.ts(2026, 12, 16, 19, 0), incoming: false, msat: 21_000),
            Self.fee("f3", at: Self.ts(2026, 12, 16, 18, 10), tribe: "stadeum"),
            Self.fee("f4", at: Self.ts(2026, 12, 15, 14, 0), tribe: "stakwork tasks"),
            Self.fee("f5", at: Self.ts(2026, 12, 15, 11, 0), tribe: "stadeum"),
        ]

        let entries = PaymentListEntry.summarize(items, calendar: Self.utc)
        #expect(entries.count == 4)

        guard case .payment(let first) = entries[0],
              case .messageFees(let dec16) = entries[1],
              case .payment(let third) = entries[2],
              case .messageFees(let dec15) = entries[3] else {
            Issue.record("Unexpected entry structure: \(entries)")
            return
        }

        #expect(first.id == "p1")
        #expect(third.id == "p2")

        // Dec 16: 3 outgoing 3-sat fees -> -9 sats, positioned at the newest fee (21:10).
        #expect(dec16.count == 3)
        #expect(dec16.netMsat == -9_000)
        #expect(dec16.netMagnitudeMsat == 9_000)
        #expect(dec16.isNetInflow == false)
        #expect(dec16.date == Date(millisecondsSince1970: Self.ts(2026, 12, 16, 21, 10)))
        #expect(dec16.items.map(\.id) == ["f1", "f2", "f3"])

        // Dec 15: 2 outgoing 3-sat fees -> -6 sats.
        #expect(dec15.count == 2)
        #expect(dec15.netMsat == -6_000)
        #expect(dec15.netMagnitudeMsat == 6_000)
        #expect(dec15.isNetInflow == false)
        #expect(dec15.items.map(\.id) == ["f4", "f5"])
    }

    @Test func netInflowOutflowAndZeroBalancePerDay() {
        let inflowDay = [
            Self.fee("in1", at: Self.ts(2026, 12, 17, 12, 0), incoming: true),
            Self.fee("in2", at: Self.ts(2026, 12, 17, 11, 0), incoming: true),
            Self.fee("out1", at: Self.ts(2026, 12, 17, 10, 0), incoming: false),
        ]
        let balancedDay = [
            Self.fee("in3", at: Self.ts(2026, 12, 16, 12, 0), incoming: true),
            Self.fee("out2", at: Self.ts(2026, 12, 16, 11, 0), incoming: false),
        ]

        let entries = PaymentListEntry.summarize(inflowDay + balancedDay, calendar: Self.utc)
        #expect(entries.count == 2)

        guard case .messageFees(let inflow) = entries[0],
              case .messageFees(let balanced) = entries[1] else {
            Issue.record("Expected two daily summaries")
            return
        }

        // +6 - 3 = +3 sats net inflow
        #expect(inflow.netMsat == 3_000)
        #expect(inflow.incomingMsat == 6_000)
        #expect(inflow.outgoingMsat == 3_000)
        #expect(inflow.netMagnitudeMsat == 3_000)
        #expect(inflow.isNetInflow == true)
        #expect(Sats.signed(msat: inflow.netMagnitudeMsat, incoming: inflow.isNetInflow) == "+3")

        // +3 - 3 = 0 sats balanced
        #expect(balanced.netMsat == 0)
        #expect(balanced.incomingMsat == 3_000)
        #expect(balanced.outgoingMsat == 3_000)
        #expect(balanced.netMagnitudeMsat == 0)
        #expect(balanced.isNetInflow == false)
        #expect(Sats.signed(msat: balanced.netMagnitudeMsat, incoming: balanced.isNetInflow) == "0")
    }

    @Test func leavesNonThreeSatJoinAndUnsettledFeesAsSeparateRows() {
        let items = [
            Self.fee("expensive", at: Self.ts(2026, 12, 17, 15, 0), msat: 10_000),
            Self.fee("join", at: Self.ts(2026, 12, 17, 14, 0), msat: 3_000, messageType: MessageType.groupJoin),
            Self.fee("request", at: Self.ts(2026, 12, 17, 13, 0), msat: 3_000, messageType: MessageType.memberRequest),
            Self.fee("failed", at: Self.ts(2026, 12, 17, 12, 0), msat: 3_000, status: .failed),
            Self.fee("pending", at: Self.ts(2026, 12, 17, 11, 0), msat: 3_000, status: .pending),
            Self.fee("regular", at: Self.ts(2026, 12, 17, 10, 0), msat: 3_000, status: .complete),
        ]

        let entries = PaymentListEntry.summarize(items, calendar: Self.utc)
        #expect(entries.count == 6)
        #expect(entries.prefix(5).allSatisfy {
            if case .payment = $0 { return true }
            return false
        })
        guard case .messageFees(let summary) = entries[5] else {
            Issue.record("Expected last entry to be the single summarized 3-sat message fee")
            return
        }
        #expect(summary.count == 1)
        #expect(summary.items.map(\.id) == ["regular"])
    }

    @Test func lightsSummaryRowWhenAnyUnderlyingFeeIsLit() {
        let items = [
            Self.fee("f1", at: Self.ts(2026, 12, 17, 12, 0), incoming: true),
            Self.fee("f2", at: Self.ts(2026, 12, 17, 11, 0), incoming: false),
        ]
        let entries = PaymentListEntry.summarize(items, calendar: Self.utc)
        #expect(entries.count == 1)
        #expect(entries[0].isLit(in: ["f1"]) == true)
        #expect(entries[0].isLit(in: ["other"]) == false)
    }
}

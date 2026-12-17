import Foundation
import PeelCore

/// One calendar day's 3-sat message fees summarized into a single row,
/// showing the net inflow or outflow for that day.
public struct DailyMessageFees: Sendable, Equatable, Identifiable {
    /// Start of the calendar day in the calendar used to group the list.
    public let day: Date
    /// The underlying 3-sat message fee items for that day, newest first.
    public let items: [PaymentItem]

    public init(day: Date, items: [PaymentItem]) {
        self.day = day
        self.items = items
    }

    /// Stable identity for this calendar day's summary row.
    public var id: String {
        "message-fees/\(Int64(day.timeIntervalSince1970))"
    }

    /// Timestamp of the newest message fee in this day.
    public var date: Date {
        items.first?.date ?? day
    }

    /// Net movement in msat: positive for net inflow, negative for net outflow, 0 when balanced.
    public var netMsat: Int64 {
        items.reduce(Int64(0)) { total, item in
            total + (item.incoming ? item.amountMsat : -item.amountMsat)
        }
    }

    /// Total incoming msat from 3-sat message fees on this day.
    public var incomingMsat: Int64 {
        items.reduce(Int64(0)) { $0 + ($1.incoming ? $1.amountMsat : 0) }
    }

    /// Total outgoing msat from 3-sat message fees on this day.
    public var outgoingMsat: Int64 {
        items.reduce(Int64(0)) { $0 + ($1.incoming ? 0 : $1.amountMsat) }
    }

    /// Magnitude of the net movement in msat (always >= 0), for `Sats.signed`.
    public var netMagnitudeMsat: Int64 {
        netMsat >= 0 ? netMsat : -netMsat
    }

    /// True when the day had a net inflow (`netMsat > 0`).
    /// When `netMsat == 0`, this is false so `SignedAmount` renders neutral `"0"`.
    public var isNetInflow: Bool {
        netMsat > 0
    }

    public var count: Int {
        items.count
    }

    public var title: String {
        String(localized: "Message fees", table: "Shared")
    }

    public var subtitle: String {
        count == 1
            ? String(localized: "\(count) message", table: "Shared")
            : String(localized: "\(count) messages", table: "Shared")
    }

    public var headline: String {
        if netMsat > 0 {
            return String(localized: "Message fees net inflow", table: "Shared")
        } else if netMsat < 0 {
            return String(localized: "Message fees net outflow", table: "Shared")
        } else {
            return String(localized: "Message fees", table: "Shared")
        }
    }
}

/// One row in the Payments list: either a standalone payment or one
/// calendar day's summarized 3-sat message fees.
public enum PaymentListEntry: Sendable, Equatable, Identifiable {
    case payment(PaymentItem)
    case messageFees(DailyMessageFees)

    public var id: String {
        switch self {
        case .payment(let item): item.id
        case .messageFees(let summary): summary.id
        }
    }

    public var date: Date {
        switch self {
        case .payment(let item): item.date
        case .messageFees(let summary): summary.date
        }
    }

    /// Whether this row includes a recently received payment in `lit`.
    public func isLit(in lit: Set<String>) -> Bool {
        switch self {
        case .payment(let item): lit.contains(item.id)
        case .messageFees(let summary): summary.items.contains { lit.contains($0.id) }
        }
    }
}

extension PaymentItem {
    /// The 3-sat message fee amount (3,000 msat) summarized daily in the transactions list.
    public static let summarizedMessageFeeMsat: Int64 = 3_000

    /// Whether this item is a settled 3-sat message fee that rolls up into
    /// its day's summary row in the transactions list.
    /// Join fees, failed/pending items, and higher-priced tribe messages stay
    /// as individual rows.
    public var isDailySummarizedMessageFee: Bool {
        guard kind == .messageFee,
              status == .complete,
              amountMsat == Self.summarizedMessageFeeMsat else {
            return false
        }
        switch message?.type {
        case MessageType.groupJoin, MessageType.memberRequest:
            return false
        default:
            return true
        }
    }
}

extension PaymentListEntry {
    /// Collapses settled 3-sat message fees in `items` (expected newest first)
    /// into one `messageFees` row per calendar day, placed at the position of
    /// that day's newest summarized message fee. All other items stay in order.
    public static func summarize(
        _ items: [PaymentItem],
        calendar: Calendar = .current
    ) -> [PaymentListEntry] {
        var summariesByDay: [Date: [PaymentItem]] = [:]
        for item in items where item.isDailySummarizedMessageFee {
            let day = calendar.startOfDay(for: item.date)
            summariesByDay[day, default: []].append(item)
        }
        guard !summariesByDay.isEmpty else {
            return items.map(PaymentListEntry.payment)
        }

        var emittedDays: Set<Date> = []
        var result: [PaymentListEntry] = []
        result.reserveCapacity(items.count)

        for item in items {
            if item.isDailySummarizedMessageFee {
                let day = calendar.startOfDay(for: item.date)
                if emittedDays.insert(day).inserted, let dayItems = summariesByDay[day] {
                    result.append(.messageFees(DailyMessageFees(day: day, items: dayItems)))
                }
            } else {
                result.append(.payment(item))
            }
        }
        return result
    }
}

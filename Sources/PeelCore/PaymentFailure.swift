import Foundation

/// Why a payment of ours failed, for the person paying. The server gives the
/// Lightning node's own error ("status: Unknown, message: \"Error calling
/// method Pay: RpcError { code: Some(209), …"): it is kept with the payment
/// (`InvoiceRecord.error`, `PaymentItem.error`) and never shown; the screens
/// show `words`.
public enum PaymentFailure: Sendable, Equatable, CaseIterable {
    /// No route to them, or none that worked in time.
    case unreachable
    case expired
    case balanceTooLow
    case alreadyPaid
    /// An earlier payment of the same invoice is still open: it may yet pay,
    /// so its words never say that nothing was sent.
    case inProgress
    case other

    /// Core Lightning's code when the text has one (its common/jsonrpc_errors.h),
    /// else what the server says in its own words.
    public init(_ error: String?) {
        let text = (error ?? "").lowercased()
        func says(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        let code = text.firstMatch(of: /code: some\((\d+)\)/).flatMap { Int($0.1) }
        self = switch code {
        case 204, 205, 209, 210: .unreachable
        case 207: .expired
        case .some: .other
        case nil where says("insufficient balance", "not enough balance"): .balanceTooLow
        case nil where says("already paid"): .alreadyPaid
        case nil where says("still in progress"): .inProgress
        case nil where says("invoice expired", "invoice has expired"): .expired
        case nil where says("no route", "find a route", "timed out"): .unreachable
        case nil: .other
        }
    }

    public var words: String {
        switch self {
        case .unreachable: String(localized: "Couldn't reach them. Nothing was sent.", table: "Shared")
        case .expired: String(localized: "This invoice has expired. Nothing was sent.", table: "Shared")
        case .balanceTooLow: String(localized: "Your balance is too low. Nothing was sent.", table: "Shared")
        case .alreadyPaid: String(localized: "This invoice was already paid.", table: "Shared")
        case .inProgress: String(localized: "A payment of this invoice is still on its way.", table: "Shared")
        case .other: String(localized: "The payment failed. Nothing was sent.", table: "Shared")
        }
    }
}

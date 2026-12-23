import Foundation
import Testing
@testable import PeelCore
@testable import PeelUI

/// A failed payment's row and detail: Peel's words, with the server's own
/// text only behind the detail's Copy.
struct PaymentFailureWordsTests {
    private static let raw = "status: Unknown, message: \"Error calling method Pay: RpcError { code: Some(209), message: \\\"Timed out\\\" }\""

    private func item(incoming: Bool = false, status: PaymentItem.Status = .failed, error: String?) -> PaymentItem {
        PaymentItem(id: "1", kind: .invoice, incoming: incoming, amountMsat: 21_000_000, timestamp: 1, status: status, error: error)
    }

    @Test func aFailedPaymentNeverShowsTheServersText() {
        let failed = item(error: Self.raw)
        #expect(failed.subtitle == "Couldn't reach them. Nothing was sent.")
        #expect(failed.statusFact.text == "Couldn't reach them. Nothing was sent.")
        #expect(failed.errorDetails == Self.raw)
    }

    @Test func aFailureWithNoReasonSaysSo() {
        let failed = item(error: nil)
        #expect(failed.failureWords == nil && failed.errorDetails == nil)
        #expect(failed.statusFact.text == "Failed, nothing was sent")
    }

    @Test func onesNotReceivedKeepTheirWords() {
        let missing = item(incoming: true, error: PaymentItem.notArrived)
        #expect(missing.subtitle == PaymentItem.notArrived && missing.statusFact.text == PaymentItem.notArrived)
        #expect(missing.errorDetails == nil)
        let failed = item(incoming: true, error: Self.raw)
        #expect(failed.failureWords == nil && failed.statusFact.text == "Not received" && failed.errorDetails == Self.raw)
    }

    @Test func onlyAFailureHasWords() {
        let paid = item(status: .complete, error: Self.raw)
        #expect(paid.failureWords == nil && paid.errorDetails == nil)
    }
}

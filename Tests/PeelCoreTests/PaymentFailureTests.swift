import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// What a server's reason for a failed payment says to the person paying.
struct PaymentFailureTests {
    /// The mixer's words for a refused Lightning payment.
    static let timedOut = """
        status: Unknown, message: "Error calling method Pay: RpcError { code: Some(209), message: \\"Timed out after \
        after 12 attempts. We got temporary_channel_failure for 700000x1x0/0, assuming it can't carry \
        1000000msat\\", data: None }", details: [], metadata: MetadataMap { headers: {} }
        """

    private static func rpc(_ code: Int, _ message: String) -> String {
        "status: Unknown, message: \"Error calling method Pay: RpcError { code: Some(\(code)), message: \\\"\(message)\\\", data: None }\""
    }

    @Test(arguments: [
        (timedOut, .unreachable),
        (rpc(204, "failed: WIRE_TEMPORARY_CHANNEL_FAILURE (reply from remote)"), .unreachable),
        (rpc(205, "Could not find a route"), .unreachable),
        (rpc(210, "Timed out"), .unreachable),
        ("no route", .unreachable),
        (rpc(207, "Invoice expired"), .expired),
        ("Invoice expired", .expired),
        ("insufficient balance", .balanceTooLow),
        ("not enough balance", .balanceTooLow),
        ("invoice already paid", .alreadyPaid),
        ("a payment of this invoice is still in progress", .inProgress),
        // Refused by whoever is paid; and the node's own shortage of sats, which is not the person's balance.
        (rpc(203, "Destination said it doesn't know invoice"), .other),
        (rpc(301, "Insufficient funds"), .other),
        ("not connected", .other),
        ("", .other),
        (nil, .other),
    ] as [(String?, PaymentFailure)])
    func aReasonIsReadByItsCodeThenItsWords(error: String?, failure: PaymentFailure) {
        #expect(PaymentFailure(error) == failure)
    }

    @Test func theWordsAreShortAndNeverTheServersOwn() {
        #expect(PaymentFailure(Self.timedOut).words == "Couldn't reach them. Nothing was sent.")
        for failure in PaymentFailure.allCases {
            #expect(failure.words.count < 50)
        }
        // Something of it may have been sent.
        #expect(!PaymentFailure.inProgress.words.contains("Nothing"))
        #expect(!PaymentFailure.alreadyPaid.words.contains("Nothing"))
    }

    /// The core repeats the server's reason as an error of its own
    /// (`RunReturn.error`), which the apps show as a notice.
    @Test func aFailedPaymentsNoticeIsInPeelsWords() async throws {
        let profile = TempProfile()
        let storage = try registeredStorage(profile, contact: nil, Storage.Commit())
        var commit = Storage.Commit()
        commit.invoices = [InvoiceRecord(
            paymentHash: uuid(1), incoming: false, bolt11: "lnbc1", amountMsat: 21_000_000, memo: "", payee: keyG,
            createdAt: 1, status: .pending, tag: "i1"
        )]
        _ = try storage.apply(commit)
        let engine = try testEngine(storage)
        for (time, tag) in [("1", "i1"), ("2", "text")] {
            let status = try String(decoding: JSONSerialization.data(
                withJSONObject: ["tag": tag, "status": "FAILED", "message": Self.timedOut]), as: UTF8.self)
            _ = try await engine.commit(coreResult(sentStatus: status, error: Self.timedOut), time: time, expectedSender: nil)
        }
        await engine.close()
        var shown: [String] = []
        for await event in engine.events {
            if case .coreError(let message) = event { shown.append(message) }
        }
        // Another send's error is not a payment's: as it came.
        #expect(shown == ["Couldn't reach them. Nothing was sent.", Self.timedOut])
        // Kept whole with the payment.
        #expect(try storage.invoice(paymentHash: uuid(1), incoming: false)?.error == Self.timedOut)
    }
}

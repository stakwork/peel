import Foundation
import Testing
@testable import PeelCore
@testable import PeelUI

/// The insufficient-balance notice shared by the iPhone and Mac Pay screens
/// (`AppModel.insufficientBalanceBlocker`): names the balance, distinguishes
/// routing-fee sweeps from over-balance and waiting sats, and drops the
/// "try an invoice for …" ceiling when nothing is payable.
@MainActor
struct InvoiceBlockerTests {
    @Test func fullBalanceSweepNamesRoutingFeesAndMaxInvoice() {
        let blocker = AppModel.insufficientBalanceBlocker(
            invoiceMsat: 13_577_000, balanceMsat: 13_577_500
        )
        #expect(blocker.title == "Not enough balance")
        #expect(
            blocker.detail
                == "Your \(13_577.formatted()) sat balance doesn't cover routing fees too. Try an invoice for \(13_443.formatted()) sats or less."
        )
    }

    @Test func overBalanceStatesBalanceAndMaxInvoice() {
        let blocker = AppModel.insufficientBalanceBlocker(
            invoiceMsat: 25_000_000, balanceMsat: 13_577_500
        )
        #expect(blocker.title == "Not enough balance")
        #expect(
            blocker.detail
                == "Your balance is \(13_577.formatted()) sats. Try an invoice for \(13_443.formatted()) sats or less."
        )
    }

    @Test func waitingSatsShowsAvailableAndWaitingAmounts() {
        let blocker = AppModel.insufficientBalanceBlocker(
            invoiceMsat: 13_577_000, balanceMsat: 15_000_000, waitingMsat: 4_000_000
        )
        #expect(blocker.title == "Not enough balance")
        #expect(
            blocker.detail
                == "\(11_000.formatted()) sats available (\(4_000.formatted()) waiting). Try an invoice for \(10_891.formatted()) sats or less."
        )
    }

    @Test func subSatWaitingDoesNotShowZeroWaiting() {
        let blocker = AppModel.insufficientBalanceBlocker(
            invoiceMsat: 25_000_000, balanceMsat: 13_577_500, waitingMsat: 500
        )
        #expect(blocker.title == "Not enough balance")
        #expect(
            blocker.detail
                == "Your balance is \(13_577.formatted()) sats. Try an invoice for \(13_442.formatted()) sats or less."
        )
    }

    @Test func minimumFeeBoundarySwitchesAtElevenSats() {
        let below = AppModel.insufficientBalanceBlocker(invoiceMsat: 1_000_000, balanceMsat: 8_000)
        #expect(below.title == "Not enough balance")
        #expect(below.detail == "Your balance is 8 sats, which isn't enough for this invoice.")

        let atReserve = AppModel.insufficientBalanceBlocker(invoiceMsat: 1_000_000, balanceMsat: 10_000)
        #expect(atReserve.detail == "Your balance is 10 sats, which isn't enough for this invoice.")

        let unknown = AppModel.insufficientBalanceBlocker(invoiceMsat: 1_000_000, balanceMsat: nil)
        #expect(unknown.detail == "Your balance is 0 sats, which isn't enough for this invoice.")

        let oneSat = AppModel.insufficientBalanceBlocker(invoiceMsat: 5_000, balanceMsat: 11_000)
        #expect(oneSat.detail == "Your 11 sat balance doesn't cover routing fees too. Try an invoice for 1 sat or less.")
    }

    @Test func waitingSatsWithNoPayableCeilingNeverSuggestsZeroSats() {
        let partial = AppModel.insufficientBalanceBlocker(
            invoiceMsat: 1_000_000, balanceMsat: 5_008_000, waitingMsat: 5_000_000
        )
        #expect(partial.title == "Not enough balance")
        #expect(partial.detail == "8 sats available (\(5_000.formatted()) waiting), which isn't enough for this invoice.")

        let clamped = AppModel.insufficientBalanceBlocker(
            invoiceMsat: 1_000_000, balanceMsat: 4_000_000, waitingMsat: 5_000_000
        )
        #expect(clamped.detail == "0 sats available (\(5_000.formatted()) waiting), which isn't enough for this invoice.")
    }
}

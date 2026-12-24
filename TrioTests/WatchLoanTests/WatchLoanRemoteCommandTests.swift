import Foundation
import Testing

@testable import Trio

/// Remote commands during Trio on Watch: which go to the watch (`TrioRemoteControl+WatchLoan`).
@Suite("Trio on Watch: remote commands") struct WatchLoanRemoteCommandTests {
    @Test("Treatments go to the watch, the rest waits until the loan ends") func routing() {
        let toWatch: Set<TrioRemoteControl.CommandType> = [
            .bolus, .meal, .startOverride, .cancelOverride, .tempTarget, .cancelTempTarget
        ]
        for type in TrioRemoteControl.CommandType.allCases {
            #expect(type.goesToWatchDuringLoan == toWatch.contains(type), "\(type)")
        }
    }

    @Test("Carbs within 5 minutes of now go with the bolus in one step") func mealNow() {
        #expect(TrioRemoteControl.watchMealNowTolerance == 5 * 60)
    }

    @Test("A relayed bolus stays pending for the guard unless the watch refused it or it wasn't sent") func pending() {
        #expect(TrioRemoteControl.keepsPendingWatchBolus(after: .answered(.done)))
        #expect(TrioRemoteControl.keepsPendingWatchBolus(after: .answered(.unconfirmed)))
        #expect(TrioRemoteControl.keepsPendingWatchBolus(after: .noAnswer))
        #expect(!TrioRemoteControl.keepsPendingWatchBolus(after: .answered(.refused(reason: "Max IOB"))))
        #expect(!TrioRemoteControl.keepsPendingWatchBolus(after: .notSent))
        #expect(!TrioRemoteControl.keepsPendingWatchBolus(after: nil))
    }

    @Test("Only a bolus step with insulin counts as a bolus") func bolusUnits() {
        #expect(WatchLoanTreatment.bolus(units: 1.5, carbs: 20).bolusUnits == 1.5)
        #expect(WatchLoanTreatment.bolus(units: 0, carbs: 20).bolusUnits == nil)
        #expect(WatchLoanTreatment.carbs(grams: 20, at: Date()).bolusUnits == nil)
        #expect(WatchLoanTreatment.cancelOverride.bolusUnits == nil)
    }

    @Test("A meal bolus waits at most a minute for its carbs") func mealBolusWait() {
        #expect(TrioRemoteControl.watchMealBolusMaxWait == 60)
    }
}

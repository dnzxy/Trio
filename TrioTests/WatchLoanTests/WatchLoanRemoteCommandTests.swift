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
}

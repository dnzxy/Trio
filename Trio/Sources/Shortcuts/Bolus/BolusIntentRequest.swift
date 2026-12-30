import Combine
import CoreData
import Foundation

final class BolusIntentRequest: BaseIntentsRequest {
    func bolus(_ bolusAmount: Double) async throws -> String {
        switch settingsManager.settings.bolusShortcut {
        case .notAllowed:
            return String(
                localized:
                "Bolusing via Shortcuts is disabled in Trio settings."
            )

        case .limitWithSafetyChecks:
            let requestedAmount = Decimal(bolusAmount)
            let validation = try await bolusSafetyValidator.validate(bolusAmount: requestedAmount)

            if case let .rejected(reason) = validation {
                return reason.localizedMessage(requestedAmount: requestedAmount)
            }

            let bolusQuantity = apsManager.roundBolus(amount: requestedAmount)
            await apsManager.enactBolus(amount: Double(bolusQuantity), isSMB: false, callback: nil)
            return String(
                localized:
                "A bolus command of \(bolusQuantity.formatted()) U of insulin was sent."
            )
        }
    }

    func bolusExternal(_ bolusAmount: Double) async throws -> String {
        var bolusQuantity: Decimal = 0
        var maxExternal: Decimal { settingsManager.pumpSettings.maxBolus * PumpSettings.maxExternalFactor }
        if Decimal(bolusAmount) > maxExternal {
            return String(
                localized:
                "The external bolus cannot be larger than 3 x the pump setting max bolus (\(settingsManager.pumpSettings.maxBolus.description))."
            )
        } else {
            bolusQuantity = apsManager.roundBolus(amount: Decimal(bolusAmount))
            if resolver.resolve(WatchLoanGate.self)?.phoneMayCommandPump == false {
                return await sendExternalToWatch(bolusQuantity)
            }
            await pumpHistoryStorage.storeExternalInsulinEvent(amount: bolusQuantity, timestamp: Date())
            // perform determine basal sync
            try await apsManager.determineBasalSync()

            return String(
                localized:
                "An external bolus of \(bolusQuantity.formatted()) U of insulin was recorded."
            )
        }
    }

    /// Trio on Watch doses on what the watch knows, so the watch books it and the phone gets it back with its records.
    @MainActor private func sendExternalToWatch(_ units: Decimal) async -> String {
        let treatment = WatchLoanTreatment.externalInsulin(
            units: units,
            carbs: 0,
            at: Date()
        )
        guard let requests = resolver.resolve(WatchRequestCenter.self), requests.canSend(treatment) else {
            return String(
                localized: "Your watch is still working on your last bolus. Nothing new was sent.",
                comment: "Treatments during Trio on Watch: a second bolus while the first has no answer"
            )
        }
        switch await requests.send(treatment, waitingUpTo: 15) {
        case .answered(.done):
            return String(
                localized: "\(units.formatted()) U of external insulin was saved on your watch.",
                comment: "Shortcut answer during Trio on Watch"
            )
        case let .some(result):
            return result.text(for: treatment)
        case nil:
            return String(
                localized: "Sent to your watch, but not confirmed yet. Check your watch before you log it again.",
                comment: "Shortcut answer during Trio on Watch: external insulin without an answer from the watch"
            )
        }
    }
}

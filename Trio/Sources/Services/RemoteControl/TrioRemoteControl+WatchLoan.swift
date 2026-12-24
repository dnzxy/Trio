import CoreData
import Foundation

/// Remote commands while Trio on Watch holds the pump.
///
/// The watch doesn't receive what this phone stores (G-8), so a treatment command is not stored here: it goes to the
/// watch through the same relay as this phone's own Treatments and Adjustments screens (`WatchRequestCenter`), the
/// watch runs it with the same checks as its own buttons (max bolus and max IOB on the watch's current IOB, the
/// low-glucose warning, a bolus that would need confirming on the watch is refused), and the sender gets the watch's
/// answer. Home shows the request like one from this phone.
///
/// What the watch can't take during a loan (fat and protein, a temp target that isn't one of the presets, meal edits
/// and deletes, profile commands) is refused with the reason, as before.
extension TrioRemoteControl.CommandType {
    /// Commands the watch can run while it holds the pump.
    var goesToWatchDuringLoan: Bool {
        switch self {
        case .bolus,
             .cancelOverride,
             .cancelTempTarget,
             .meal,
             .startOverride,
             .tempTarget:
            return true
        case .deleteMeal,
             .deleteProfile,
             .editMeal,
             .saveProfile,
             .saveScheduledSwitches,
             .switchProfile,
             .unknown:
            return false
        }
    }
}

extension TrioRemoteControl {
    /// A meal's carbs this far from now count as "now": the watch books them with the bolus in one step.
    static let watchMealNowTolerance: TimeInterval = 5 * 60

    /// Hands a treatment command to the watch and answers the sender with what the watch did.
    @MainActor func relayToWatch(_ payload: CommandPayload) async {
        guard let requests = TrioApp.resolver.resolve(WatchRequestCenter.self) else {
            await logError("Trio on Watch is running, and its requests can't be sent from this iPhone.", payload: payload)
            return
        }

        switch payload.commandType {
        case .bolus:
            guard let units = payload.bolusAmount, units > 0 else {
                await logError("Command rejected: bolus amount is missing or invalid.", payload: payload)
                return
            }
            // as on this phone: a bolus the sender didn't know of since it fetched the treatments stops this one
            if let rejection = await watchTreatmentGuardRejection(payload, bolusAmount: units, checkCarbs: false) {
                await logError(rejection, payload: payload)
                return
            }
            await sendToWatch(.bolus(units: units, carbs: 0), payload: payload, requests: requests)

        case .meal:
            await relayMealToWatch(payload, requests: requests)

        case .startOverride:
            guard let name = payload.overrideName, !name.isEmpty else {
                await logError("Command rejected: override name is missing.", payload: payload)
                return
            }
            guard let presetID = await overridePresetID(named: name) else {
                await logError("Command rejected: no override preset named \"\(name)\".", payload: payload)
                return
            }
            await sendToWatch(.startAdjustment(.override, presetID: presetID), payload: payload, requests: requests, presetName: name)

        case .tempTarget:
            guard let target = payload.target, let duration = payload.duration else {
                await logError("Command rejected: temp target or duration is missing.", payload: payload)
                return
            }
            // the watch starts presets only during a loan; one with the same target and duration is the same thing
            guard let preset = await tempTargetPreset(target: Decimal(target), duration: Decimal(duration)) else {
                await logError(
                    "Trio on Watch is running: only a temp target preset can be started, and none has \(target) mg/dL for \(duration) minutes.",
                    payload: payload
                )
                return
            }
            await sendToWatch(
                .startAdjustment(.tempTarget, presetID: preset.id),
                payload: payload,
                requests: requests,
                presetName: preset.name
            )

        case .cancelOverride:
            await sendToWatch(.cancelOverride, payload: payload, requests: requests)

        case .cancelTempTarget:
            await sendToWatch(.cancelTempTarget, payload: payload, requests: requests)

        default:
            await logError(
                "Trio on Watch is running. This remote command waits until it ends.",
                payload: payload,
                ack: RemoteCommandAck(commandId: payload.commandId, mealId: payload.mealId, result: .rejected)
            )
        }
    }

    /// Carbs, with a bolus when one came along. Fat and protein the watch doesn't take, so the whole meal is refused
    /// rather than half of it booked.
    @MainActor private func relayMealToWatch(_ payload: CommandPayload, requests: WatchRequestCenter) async {
        if (payload.fat ?? 0) > 0 || (payload.protein ?? 0) > 0 {
            await logError(
                "Trio on Watch is running: fat and protein can't be entered until it ends. Nothing was saved.",
                payload: payload
            )
            return
        }
        let grams = Decimal(max(payload.carbs ?? 0, 0))
        let units = payload.bolusAmount ?? 0
        guard grams > 0 || units > 0 else {
            await logError("Command rejected: no carbs and no bolus.", payload: payload)
            return
        }
        if let rejection = await watchTreatmentGuardRejection(payload, bolusAmount: units > 0 ? units : nil, checkCarbs: grams > 0) {
            await logError(rejection, payload: payload)
            return
        }

        let now = Date()
        let at = payload.scheduledTime.map { Date(timeIntervalSince1970: $0) } ?? now
        guard units > 0 else {
            await sendToWatch(.carbs(grams: grams, at: at), payload: payload, requests: requests)
            return
        }
        if abs(at.timeIntervalSince(now)) <= Self.watchMealNowTolerance {
            // the watch books both in one step, as its own Bolus button does
            await sendToWatch(.bolus(units: units, carbs: grams), payload: payload, requests: requests)
            return
        }
        // carbs at another time: those first, then the bolus alone, only once the carbs are saved
        guard grams > 0 else {
            await sendToWatch(.bolus(units: units, carbs: 0), payload: payload, requests: requests)
            return
        }
        let carbsResult = await requests.send(.carbs(grams: grams, at: at))
        guard carbsResult == .answered(.done) else {
            await answer(carbsResult, for: .carbs(grams: grams, at: at), payload: payload)
            return
        }
        await sendToWatch(.bolus(units: units, carbs: 0), payload: payload, requests: requests, carbsSaved: true)
    }

    @MainActor private func sendToWatch(
        _ treatment: WatchLoanTreatment,
        payload: CommandPayload,
        requests: WatchRequestCenter,
        presetName: String? = nil,
        carbsSaved: Bool = false
    ) async {
        guard requests.canSend(treatment) else {
            await logError(
                carbsSaved
                    ? "Carbs were saved on the watch, but it is still working on an earlier bolus. The bolus was not sent."
                    : "Trio on Watch is still working on an earlier request. Nothing new was sent.",
                payload: payload
            )
            return
        }
        if case .bolus = treatment, let returnInfo = payload.returnNotification {
            await RemoteNotificationResponseManager.shared.sendResponseNotification(
                to: returnInfo,
                commandType: payload.commandType,
                success: true,
                message: "Sending bolus to Apple Watch..."
            )
        }
        let result = await requests.send(treatment, presetName: presetName)
        await answer(result, for: treatment, payload: payload, carbsSaved: carbsSaved)
    }

    /// The watch's answer, worded for the sender. An unanswered bolus is "may have been given": never "not given".
    private func answer(
        _ result: WatchRequestCenter.Result?,
        for treatment: WatchLoanTreatment,
        payload: CommandPayload,
        carbsSaved: Bool = false
    ) async {
        let carbsNote = carbsSaved ? "Carbs were saved. " : ""
        switch result {
        case .answered(.done):
            let message: String
            switch treatment {
            case .bolus: message = "Bolus started by Apple Watch"
            case .carbs: message = "Carbs saved on Apple Watch"
            case .startAdjustment(.override, _): message = "Override started on Apple Watch"
            case .startAdjustment(.tempTarget, _): message = "Temp target started on Apple Watch"
            case .cancelOverride: message = "Override cancelled on Apple Watch"
            case .cancelTempTarget: message = "Temp target cancelled on Apple Watch"
            default: message = "Done on Apple Watch"
            }
            await logSuccess(
                "Remote command run by Apple Watch. \(payload.humanReadableDescription())",
                payload: payload,
                customNotificationMessage: message
            )
        case let .answered(.refused(reason)):
            await logError(carbsNote + "Apple Watch didn't run it: \(reason)", payload: payload)
        case .answered(.unconfirmed),
             .noAnswer:
            if case .bolus = treatment {
                await logError(carbsNote + Self.uncertainDeliveryMessage, payload: payload)
            } else {
                await logError(
                    carbsNote + "No answer from Apple Watch yet. Check Trio before sending it again.",
                    payload: payload
                )
            }
        case .notSent:
            await logError(
                carbsNote + "Trio on Watch is starting or ending. Nothing was sent; try again in a moment.",
                payload: payload
            )
        case .none:
            await logError(carbsNote + "Trio on Watch is still working on an earlier request. Nothing new was sent.", payload: payload)
        }
    }

    /// The phone's remote treatment guard (`RemoteTreatmentGuard`), as for a command this phone would run.
    private func watchTreatmentGuardRejection(_ payload: CommandPayload, bolusAmount: Decimal?, checkCarbs: Bool) async -> String? {
        do {
            return try await treatmentGuardRejection(for: payload, bolusAmount: bolusAmount, checkCarbs: checkCarbs)
        } catch {
            return "Command rejected: the treatment check failed (\(error.localizedDescription))."
        }
    }

    /// The id the watch knows the preset by: the one in the copy of the phone's presets it took with the pump.
    private func overridePresetID(named name: String) async -> String? {
        guard let ids = try? await overrideStorage.fetchForOverridePresets() else { return nil }
        let context = CoreDataStack.shared.newTaskContext()
        return await context.perform {
            ids.compactMap { try? context.existingObject(with: $0) as? OverrideStored }
                .first { $0.name == name }?.id
        }
    }

    private func tempTargetPreset(target: Decimal, duration: Decimal) async -> (id: String, name: String)? {
        guard let ids = try? await tempTargetsStorage.fetchForTempTargetPresets() else { return nil }
        let context = CoreDataStack.shared.newTaskContext()
        return await context.perform {
            ids.compactMap { try? context.existingObject(with: $0) as? TempTargetStored }
                .first { $0.target?.decimalValue == target && ($0.duration?.decimalValue ?? 0) == duration }
                .flatMap { preset in
                    guard let id = preset.id?.uuidString else { return nil }
                    return (id, preset.name ?? "Temp target")
                }
        }
    }
}

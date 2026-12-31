import CoreData
import Foundation
import UIKit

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
    /// A meal bolus that waits for its carbs to be saved first is dropped when that took longer: the decision to give
    /// it was made on what was known when the command came.
    static let watchMealBolusMaxWait: TimeInterval = 60

    /// Checks the command, then hands it to the watch. The push that brought it gets its answer right away ("sent to
    /// Apple Watch"); the watch's answer follows as a second notice, under a background task, since iOS gives a push
    /// about 30 s and the watch may take minutes to answer.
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
            await start([.bolus(units: units, carbs: 0)], payload: payload, requests: requests)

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
            await start([.startAdjustment(.override, presetID: presetID)], payload: payload, requests: requests, presetName: name)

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
            await start(
                [.startAdjustment(.tempTarget, presetID: preset.id)],
                payload: payload,
                requests: requests,
                presetName: preset.name
            )

        case .cancelOverride:
            await start([.cancelOverride], payload: payload, requests: requests)

        case .cancelTempTarget:
            await start([.cancelTempTarget], payload: payload, requests: requests)

        default:
            await logError(
                "Trio on Watch is running. This remote command waits until it ends.",
                payload: payload,
                ack: RemoteCommandAck(commandId: payload.commandId, mealId: payload.mealId, result: .rejected)
            )
        }
    }

    /// Carbs, with a bolus when one came along. Fat and protein the watch doesn't take, so the whole meal is refused
    /// rather than half of it booked. The limits are this phone's, as for a meal it would store (`handleMealCommand`).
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
        let maxCarbs = TrioApp.resolver.resolve(SettingsManager.self)?.settings.maxCarbs ?? 0
        if grams > maxCarbs {
            await logError(
                "Command rejected: carbs amount (\(grams)g) exceeds the maximum allowed (\(maxCarbs)g).",
                payload: payload
            )
            return
        }
        if let rejection = await watchTreatmentGuardRejection(payload, bolusAmount: units > 0 ? units : nil, checkCarbs: grams > 0) {
            await logError(rejection, payload: payload)
            return
        }

        let now = Date()
        let at = payload.scheduledTime.map { Date(timeIntervalSince1970: $0) } ?? now
        if units <= 0 {
            await start([.carbs(grams: grams, at: at)], payload: payload, requests: requests)
        } else if grams <= 0 {
            await start([.bolus(units: units, carbs: 0)], payload: payload, requests: requests)
        } else if abs(at.timeIntervalSince(now)) <= Self.watchMealNowTolerance {
            // the watch books both in one step, as its own Bolus button does
            await start([.bolus(units: units, carbs: grams)], payload: payload, requests: requests)
        } else {
            // carbs at another time: those first, then the bolus alone, only once the carbs are saved
            await start([.carbs(grams: grams, at: at), .bolus(units: units, carbs: 0)], payload: payload, requests: requests)
        }
    }

    /// Sends `steps` one after another, each only once the one before is done. A bolus among them is pending for
    /// the phone's remote treatment guard from now (`pendingRemoteBolus`), as one this phone gives is, so a second
    /// command that didn't know of it is stopped; it stays pending unless the watch refused it or it was never sent.
    @MainActor private func start(
        _ steps: [WatchLoanTreatment],
        payload: CommandPayload,
        requests: WatchRequestCenter,
        presetName: String? = nil
    ) async {
        guard let first = steps.first else { return }
        guard requests.canSend(first) else {
            await logError("Trio on Watch is still working on an earlier request. Nothing new was sent.", payload: payload)
            return
        }

        var pending: RemoteTreatmentGuard.InFlightBolus?
        if let units = steps.compactMap(\.bolusUnits).first {
            // in the pump's steps, as the watch gives it and the phone's history will show it
            let rounded = Self.pendingBolusUnits(
                requested: units,
                roundToSupportedVolume: apsManager.pumpManager.map { pump in
                    { pump.roundToSupportedBolusVolume(units: $0) }
                }
            )
            let bolus = RemoteTreatmentGuard.InFlightBolus(date: Date(), units: rounded, syncIdentifier: nil)
            pendingRemoteBolus = bolus
            pending = bolus
        }

        if let returnInfo = payload.returnNotification {
            await RemoteNotificationResponseManager.shared.sendResponseNotification(
                to: returnInfo,
                commandType: payload.commandType,
                success: true,
                message: "Sent to Apple Watch, waiting for its answer..."
            )
        }

        // the sender may also have sent it straight to the watch: with the same key, the watch acts on one copy
        let key = HandledRemoteCommands.key(of: payload)

        // the push's handler returns now; the watch's answer comes under a background task, ended when iOS ends the
        // time it gives (the answer then goes out when Trio runs again: the watch's reply wakes it)
        let background = WatchRelayBackgroundTask()
        Task { @MainActor in
            defer { background.end() }
            var carbsSaved = false
            var startedAt = Date()
            for (index, step) in steps.enumerated() {
                if index > 0 {
                    guard Date().timeIntervalSince(startedAt) <= Self.watchMealBolusMaxWait else {
                        if let pending { self.clearPendingRemoteBolus(pending) }
                        await self.logError(
                            "Carbs were saved. The bolus was not sent: saving the carbs on Apple Watch took too long. Check Trio before sending it again.",
                            payload: payload
                        )
                        return
                    }
                    guard requests.canSend(step) else {
                        if let pending { self.clearPendingRemoteBolus(pending) }
                        await self.logError(
                            "Carbs were saved. The bolus was not sent: Apple Watch is still working on an earlier bolus.",
                            payload: payload
                        )
                        return
                    }
                }
                startedAt = Date()
                let result = await requests.send(step, presetName: presetName, remoteCommandKey: key)
                if step.bolusUnits != nil, let pending, !Self.keepsPendingWatchBolus(after: result) {
                    self.clearPendingRemoteBolus(pending)
                }
                let isLast = index == steps.count - 1
                if isLast || result != .answered(.done) {
                    // answered straight to the sender: the watch ran the whole command, its bolus too, unless it refused
                    var answeredSender = false
                    if case .answeredSender? = result { answeredSender = true }
                    if !isLast, let pending, !(answeredSender && Self.keepsPendingWatchBolus(after: result)) {
                        self.clearPendingRemoteBolus(pending)
                    }
                    await self.answer(result, for: step, payload: payload, carbsSaved: carbsSaved)
                    return
                }
                if case .carbs = step { carbsSaved = true }
            }
        }
    }

    /// A relayed bolus stays pending for the guard when the watch gave it or may have: until the phone's history has
    /// it from the watch's records.
    static func keepsPendingWatchBolus(after result: WatchRequestCenter.Result?) -> Bool {
        switch result?.plain {
        case .answered(.done),
             .answered(.unconfirmed),
             .noAnswer:
            return true
        case .answered(.refused),
             .notSent,
             .none:
            return false
        case .answered(.answeredSender),
             .answeredSender:
            // `plain` never gives these
            return true
        }
    }

    /// The watch's answer, worded for the sender. An unanswered bolus is "may have been given": never "not given".
    private func answer(
        _ result: WatchRequestCenter.Result?,
        for treatment: WatchLoanTreatment,
        payload: CommandPayload,
        carbsSaved: Bool = false
    ) async {
        let carbsNote = carbsSaved ? "Carbs were saved. " : ""
        if case let .answeredSender(outcome)? = result {
            // the sender already has the watch's own answer: only the log here
            info(
                .remote,
                "Remote command answered by Apple Watch straight to the sender (\(outcome)). \(payload.humanReadableDescription())"
            )
            return
        }
        switch result?.plain {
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
        case .answered(.answeredSender),
             .answeredSender:
            // `plain` never gives these, and an answer straight to the sender returned above
            break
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

extension WatchLoanTreatment {
    /// The insulin of a bolus step; nil for anything else.
    var bolusUnits: Decimal? {
        if case let .bolus(units, _) = self, units > 0 { return units }
        return nil
    }
}

/// One background task, ended once: by the relay when it is done, or by iOS's expiration, whichever comes first.
@MainActor private final class WatchRelayBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Remote command to Apple Watch") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

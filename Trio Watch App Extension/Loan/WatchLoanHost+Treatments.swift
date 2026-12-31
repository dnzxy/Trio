import Foundation
import LoopKit

/// Treatments on the watch while it holds the pump: bolus and carbs, suspend and resume, and cancelling the
/// override or temp target the loan started with, and start one of the phone's presets.
extension WatchLoanHost {
    /// Glucose for a bolus, newest first, as the loop reads it (smoothed when smoothing is on), and the newest one's
    /// unsmoothed value.
    func bolusGlucose(
        _ snapshot: WatchLoanSnapshot,
        now: Date
    ) -> (readings: [(date: Date?, glucose: Int16)], newestRaw: Int16?) {
        let own = records.snapshot.glucose
        let all = snapshot.oref.glucose + own
        let newestID = all.max { $0.dateString < $1.dateString }?.id
        let glucose = WatchLoopInputs.smoothed(
            all,
            snapshot: snapshot,
            ownReadings: own,
            now: now,
            smoother: bolusSmoother(for: snapshot, newestID: newestID)
        ).sorted { $0.dateString > $1.dateString }
        let readings = glucose.map { (date: Optional($0.dateString), glucose: Int16($0.glucose ?? $0.sgv ?? 0)) }
        let raw = glucose.first.flatMap { WatchLoopInputs.rawGlucose(snapshot: snapshot, ownReadings: own)[$0.id] }
        return (readings, raw ?? readings.first?.glucose)
    }

    /// The calculator's recommendation from the last determination; nil before the first cycle.
    func recommendBolus(carbs: Decimal) -> CalculationResult? {
        guard let snapshot, let pump, let outputs = lastOutputs, let determination = outputs.determination,
              let isf = determination.isf ?? outputs.profile.sens,
              let carbRatio = outputs.profile.carbRatio,
              let target = determination.current_target
        else { return nil }
        let now = env.now()
        let (readings, newestRaw) = bolusGlucose(snapshot, now: now)
        let glucose = BolusCalculator.glucoseVariables(readings: readings, rawGlucose: newestRaw, now: now)
        let preferences = snapshot.oref.preferences ?? Preferences()
        let input = CalculationInput(
            carbs: carbs,
            currentBG: glucose.currentBG,
            deltaBG: glucose.deltaBG,
            target: target,
            isf: isf,
            carbRatio: carbRatio,
            iob: outputs.iob.first?.iob ?? 0,
            cob: Int16(truncating: (outputs.meal?.mealCOB ?? 0) as NSNumber),
            useFattyMealCorrectionFactor: false,
            fattyMealFactor: snapshot.bolusCalculator.fattyMealFactor,
            useSuperBolus: false,
            sweetMealFactor: snapshot.bolusCalculator.sweetMealFactor,
            basal: outputs.profile.currentBasal ?? 0,
            fraction: snapshot.bolusCalculator.fraction,
            maxBolus: snapshot.oref.pumpSettings.maxBolus,
            maxIOB: preferences.maxIOB,
            maxCOB: preferences.maxCOB,
            minPredBG: determination.minPredBG ?? 0,
            rawBG: glucose.rawBG,
            lastLoopDate: cycleInfo.lastConfirmedCycleAt ?? .distantPast
        )
        return BolusCalculator.calculate(input, now: now) {
            Decimal(pump.roundToSupportedBolusVolume(units: $0.nearestDouble))
        }
    }

    /// A manual bolus, with optional carbs recorded first. Checked against max bolus and max IOB (recomputed now),
    /// as on the phone's bolus screen, then written down before it is sent. An unconfirmed bolus is never retried.
    /// - Parameter overriding: checks the user dialed the crown to bolus through; max bolus always runs.
    /// - Parameter decided: runs once `bolus` says whether the pump took it, before the delivery is followed; true when
    ///   the carbs were saved.
    func requestBolus(
        units: Decimal,
        carbs: Decimal = 0,
        overriding: Set<BolusSafetyCheck> = [],
        decided: ((Bool) -> Void)? = nil
    ) async {
        var accepted: LoanPump?
        var carbsSaved = false
        await serially {
            accepted = await self.bolusNow(units: units, carbs: carbs, overriding: overriding, carbsSaved: &carbsSaved)
        }
        decided?(carbsSaved)
        if let accepted {
            await followDelivery(accepted, units: units)
            // the phone shows the bolus until it hears it ended
            await serially { await self.sendRecordsWhileHolding() }
            if cycleSkippedForBolus, accepted.status.bolusState == .noBolus { await runCycle(trigger: .bolusFinished) }
            return
        }
        await serially { await self.sendRecordsIfReachable() }
    }

    /// Sends the bolus waiting for confirmation. After `BolusSafetyCheck.overrideLifetimeMinutes` every check runs
    /// again on current IOB and asks again if one still fails.
    func confirmBolus() async {
        guard let pending = pendingBolus else { return }
        pendingBolus = nil
        let overriding = BolusSafetyCheck.overridden(
            pending.checks.map(\.rawValue),
            issuedAt: pending.issuedAt.timeIntervalSince1970,
            now: env.now()
        )
        await requestBolus(units: pending.units, overriding: overriding)
    }

    /// The pump when it accepted the bolus.
    private func bolusNow(
        units: Decimal,
        carbs: Decimal,
        overriding: Set<BolusSafetyCheck>,
        carbsSaved: inout Bool
    ) async -> LoanPump? {
        bolus = .requested
        pendingBolus = nil
        guard case .holding = state, let pump, let snapshot, units > 0 else {
            bolus = .failed(String(localized: "Trio on Watch doesn't control the pump.", comment: "Watch bolus failure"))
            return nil
        }
        if !intents.isEmpty { await resolveIntents() }
        guard intents.isEmpty, !pump.status.deliveryIsUncertain else {
            bolus = .failed(String(
                localized: "The pump hasn't confirmed the last command. Check recent doses before trying again.",
                comment: "Watch bolus failure"
            ))
            return nil
        }
        if pump.status.bolusState != .noBolus {
            WatchLogger.shared.info(.bolus, "Watch bolus of \(units) U waits for the running bolus to finish")
            for second in 0 ..< Int(WatchLoanTreatmentRequest.bolusWaitLimit) where pump.status.bolusState != .noBolus {
                if second % 30 == 0 { await settleFinishedBolus(pump) }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard pump.status.bolusState == .noBolus else {
                if isPastBolusEnd(pump) {
                    bolus = .failed(String(
                        localized: "The pump hasn't confirmed the last command. Check recent doses before trying again.",
                        comment: "Watch bolus failure"
                    ))
                    return nil
                }
                bolus = .failed(String(
                    localized: "A bolus is still running. Nothing was given. Try again when it has finished.",
                    comment: "Watch bolus failure"
                ))
                return nil
            }
        }
        let now = env.now()
        // the carbs stay saved if the bolus is refused or waits for confirmation, as on the phone
        if carbs > 0 {
            do {
                let (records, entry) = (records, Self.carbsEntry(carbs, at: now))
                try await WatchLoanFiles.io { try records.storeCarbs(entry) }
                carbsSaved = true
            } catch {
                WatchLogger.shared.error(.treatments, "Storing carbs failed; no bolus sent", error: error)
                alerts.postNotSaved()
                bolus =
                    .failed(String(localized: "Trio on Watch couldn't save. Nothing was sent.", comment: "Watch bolus failure"))
                return nil
            }
        }

        let preferences = snapshot.oref.preferences ?? Preferences()
        let bolusIncrement = preferences.bolusIncrement
        var inputs = WatchLoopInputs.orefInputs(
            snapshot: snapshot,
            records: records.loopRecords(bolusIncrement: bolusIncrement),
            now: now,
            currentTemp: currentTemp(pump.status.basalDeliveryState, now: now),
            autosens: cycleInfo.autosens,
            microBolusAllowed: false,
            smoother: glucoseSmoother(for: snapshot)
        )
        inputs.autosens = inputs.autosens ?? lastOutputs?.autosens
        let currentIOB = try? await Self.runOref(inputs).iob.first?.iob
        let safety = BolusSafetyEvaluator.evaluateLimits(
            bolusAmount: units,
            maxBolus: snapshot.oref.pumpSettings.maxBolus,
            maxIOB: preferences.maxIOB,
            currentIOB: currentIOB,
            overriding: overriding
        )
        if case let .rejected(reason) = safety {
            guard reason.check.canBeOverridden else {
                WatchLogger.shared.warning(.bolus, "Watch bolus of \(units) U refused: \(reason)")
                bolus = .failed(Self.text(for: reason))
                return nil
            }
            WatchLogger.shared.info(
                .bolus,
                "Watch bolus of \(units) U needs confirmation past the \(reason.check.rawValue) check"
            )
            pendingBolus = (units, overriding.union([reason.check]), now)
            bolus = .needsConfirmation(Self.text(for: reason))
            return nil
        }
        if !overriding.isEmpty {
            WatchLogger.shared.info(.bolus, "Watch bolus of \(units) U confirmed past \(overriding.map(\.rawValue).sorted())")
        }

        WatchLogger.shared.info(.bolus, "Watch bolus of \(units) U requested, IOB \(currentIOB.map { "\($0) U" } ?? "unknown")")
        let outcome = await command(.bolus(units: units, automatic: false))
        if outcome == .confirmed {
            bolus = .accepted
            return pump
        }
        if outcome == .uncertain {
            bolus = .uncertain
        } else {
            bolus =
                .failed(String(localized: "The pump didn't take the bolus. Nothing was given.", comment: "Watch bolus failure"))
        }
        return nil
    }

    private func isPastBolusEnd(_ pump: LoanPump) -> Bool {
        guard case let .inProgress(dose) = pump.status.bolusState else { return false }
        return env.now().timeIntervalSince(dose.endDate) >= WatchLoopPolicy.bolusEndMargin
    }

    /// Asks the pump about a bolus that should be over: once the link was cut, the kit shows it running until the next
    /// status read. False when the pump didn't answer.
    @discardableResult func settleFinishedBolus(_ pump: LoanPump) async -> Bool {
        guard isPastBolusEnd(pump) else { return true }
        let before = pump.lastSync
        let synced = await withCheckedContinuation { (continuation: CheckedContinuation<Date?, Never>) in
            pump.readStatusIfOlder(than: 0) { continuation.resume(returning: $0) }
        }
        let finished = pump.status.bolusState == .noBolus
        WatchLogger.shared.info(.bolus, "Bolus past its end: \(finished ? "the pump says it finished" : "not confirmed yet")")
        return finished || synced != before
    }

    /// Accepted, then delivering until the pump reports no bolus running. The phone hears of it at the start and counts
    /// on by the clock.
    private func followDelivery(_ pump: LoanPump, units: Decimal) async {
        bolus = .delivering
        bolusDelivery = WatchLoanBolusProgress(units: units, delivered: 0, startedAt: env.now())
        bolusDelivery?.duration = pump.estimatedDuration(toBolus: NSDecimalNumber(decimal: units).doubleValue)
        await sendRecordsWhileHolding()
        let reporter = pump.createBolusProgressReporter(reportingOn: .main)
        for second in 0 ..< 600 {
            guard pump.status.bolusState != .noBolus, bolus != .cancelled else { break }
            if bolusDelivery?.isAwaitingPump(at: env.now()) == true {
                bolusDelivery?.delivered = units
                if second % 30 == 0 { await settleFinishedBolus(pump) }
            } else if let delivered = reporter?.progress.deliveredUnits {
                bolusDelivery?.delivered = Decimal(delivered)
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        bolusDelivery = nil
        if bolus == .delivering, pump.status.bolusState != .noBolus {
            bolus = .uncertain
            WatchLogger.shared.warning(.bolus, "Watch bolus not confirmed finished")
        } else if bolus == .delivering {
            bolus = .done
            WatchLogger.shared.info(.bolus, "Watch bolus delivered")
        }
    }

    func sendRecordsWhileHolding() async {
        guard case let .holding(epoch) = state else { return }
        await sendRecords(epoch: epoch)
    }

    /// True once the pump stopped it.
    @discardableResult func cancelBolus() async -> Bool {
        guard let pump, bolus == .delivering || bolus == .accepted else { return false }
        do {
            _ = try await pump.cancelBolus()
            bolus = .cancelled
            WatchLogger.shared.info(.bolus, "Watch bolus cancelled")
            return true
        } catch {
            WatchLogger.shared.warning(.bolus, "Cancelling the bolus failed", error: error)
            return false
        }
    }

    /// Carbs alone, at `date` or now; the next cycle reads them. False when they couldn't be saved.
    /// `decided` hears that before the cycle, which can take a while; so does the phone. Same for the presets below.
    @discardableResult func addCarbs(
        _ grams: Decimal,
        at date: Date? = nil,
        decided: ((Bool) -> Void)? = nil
    ) async -> Bool {
        var saved = false
        await serially {
            guard case .holding = self.state, grams > 0 else { return }
            do {
                let (records, entry) = (self.records, Self.carbsEntry(grams, at: date ?? self.env.now()))
                try await WatchLoanFiles.io { try records.storeCarbs(entry) }
                saved = true
                WatchLogger.shared.info(.treatments, "Carbs entered on the watch: \(grams) g")
                await self.sendRecordsWhileHolding()
            } catch {
                WatchLogger.shared.error(.treatments, "Storing carbs failed", error: error)
                self.alerts.postNotSaved()
            }
        }
        decided?(saved)
        await runCycle(trigger: .user)
        return saved
    }

    struct ExternalInsulinOutcome: Equatable {
        let id: UUID
        /// Nil once saved.
        let problem: String?
    }

    /// Insulin the pump didn't give, with optional carbs: counted from the next cycle on, never sent to the pump.
    /// Nil when saved, else why not. `decided` hears it before the cycle.
    @discardableResult func addExternalInsulin(
        _ units: Decimal,
        carbs: Decimal = 0,
        at date: Date? = nil,
        id: UUID = UUID(),
        decided: ((String?) -> Void)? = nil
    ) async -> String? {
        var problem: String? = String(
            localized: "Trio on Watch could not save it. Nothing was done.",
            comment: "Refusal of a request from iPhone during Trio on Watch"
        )
        await serially {
            guard case .holding = self.state, let snapshot = self.snapshot, units > 0 else { return }
            let limit = snapshot.oref.pumpSettings.maxBolus * PumpSettings.maxExternalFactor
            guard units <= limit else {
                problem = String(
                    localized: "More than the limit of \(WatchLoanAlerts.insulin(limit)) for external insulin. Nothing was saved.",
                    comment: "Refusal of an external insulin entry during Trio on Watch; the value is insulin with its unit"
                )
                return
            }
            let now = self.env.now()
            let at = min(date ?? now, now)
            let (records, entry) = (self.records, carbs > 0 ? Self.carbsEntry(carbs, at: date ?? now) : nil)
            do {
                try await WatchLoanFiles.io {
                    try records.storeExternalInsulin(
                        units: units, at: at, id: id, carbs: entry, now: now
                    )
                }
                problem = nil
                WatchLogger.shared.info(
                    .treatments,
                    "External insulin of \(units) U logged, carbs \(carbs) g"
                )
                await self.sendRecordsWhileHolding()
            } catch {
                WatchLogger.shared.error(.treatments, "Storing external insulin failed", error: error)
                self.alerts.postNotSaved()
            }
        }
        externalInsulinOutcome = .init(id: id, problem: problem)
        decided?(problem)
        if problem == nil { await runCycle(trigger: .user) }
        return problem
    }

    static func carbsEntry(_ grams: Decimal, at date: Date) -> CarbsEntry {
        OrefInputs.carbsEntry(id: UUID(), date: date, carbs: grams.nearestDouble, fat: 0, protein: 0, isFPU: false)
    }

    @discardableResult func suspendInsulin() async -> CommandOutcome {
        var outcome = CommandOutcome.notSent
        await serially {
            outcome = await self.command(.suspend)
            WatchLogger.shared.info(.treatments, "Insulin suspend from the watch: \(outcome)")
            await self.sendRecordsIfReachable()
        }
        return outcome
    }

    @discardableResult func resumeInsulin() async -> CommandOutcome {
        var outcome = CommandOutcome.notSent
        await serially {
            outcome = await self.command(.resume)
            WatchLogger.shared.info(.treatments, "Insulin resume from the watch: \(outcome)")
        }
        await runCycle(trigger: .user)
        return outcome
    }

    /// False when it couldn't be saved.
    @discardableResult func cancelOverride(decided: ((Bool) -> Void)? = nil) async -> Bool {
        var saved = false
        await serially {
            guard case .holding = self.state else { return }
            let (records, now) = (self.records, self.env.now())
            do { try await WatchLoanFiles.io { try records.cancelOverride(at: now) } } catch {
                WatchLogger.shared.error(.treatments, "Cancelling the override failed", error: error)
                self.alerts.postNotSaved()
                return
            }
            saved = true
            WatchLogger.shared.info(.treatments, "Override cancelled on the watch")
            await self.sendRecordsWhileHolding()
        }
        decided?(saved)
        await runCycle(trigger: .user)
        return saved
    }

    /// Starts one of the phone's presets in place of whatever runs; false when it couldn't be saved.
    @discardableResult func startAdjustmentConfirmed(
        _ kind: WatchLoanAdjustmentChange.Kind,
        presetID: String,
        decided: ((Bool) -> Void)? = nil
    ) async -> Bool {
        var saved = false
        await serially {
            guard case .holding = self.state, let snapshot = self.snapshot else { return }
            let name: String?
            switch kind {
            case .tempTarget: name = snapshot.tempTargetPresets.first { $0.id == presetID }?.name
            case .override: name = snapshot.overridePresets.first { $0.id == presetID }?.name
            }
            guard let name else { return }
            let (records, now) = (self.records, self.env.now())
            do {
                try await WatchLoanFiles.io { try records.startAdjustment(kind, presetID: presetID, name: name, at: now) }
                saved = true
                WatchLogger.shared.info(.treatments, "\(kind.rawValue) \(name) started on the watch")
                await self.sendRecordsWhileHolding()
            } catch {
                WatchLogger.shared.error(.treatments, "Starting the \(kind.rawValue) failed", error: error)
                self.alerts.postNotSaved()
            }
        }
        decided?(saved)
        if saved { await runCycle(trigger: .user) }
        return saved
    }

    /// False when it couldn't be saved.
    @discardableResult func cancelTempTarget(decided: ((Bool) -> Void)? = nil) async -> Bool {
        var saved = false
        await serially {
            guard case .holding = self.state else { return }
            let (records, now) = (self.records, self.env.now())
            do { try await WatchLoanFiles.io { try records.cancelTempTarget(at: now) } } catch {
                WatchLogger.shared.error(.treatments, "Cancelling the temp target failed", error: error)
                self.alerts.postNotSaved()
                return
            }
            saved = true
            WatchLogger.shared.info(.treatments, "Temp target cancelled on the watch")
            await self.sendRecordsWhileHolding()
        }
        decided?(saved)
        await runCycle(trigger: .user)
        return saved
    }

    // MARK: - Treatments asked for on the phone

    /// Runs a treatment the phone asks for through the same path and checks as the watch's own buttons, and answers
    /// with what happened. One for another loan or one that arrived too late is never run; the inbox drops copies.
    func handleTreatmentRequest(_ request: WatchLoanTreatmentRequest, epoch: Int64) async {
        let held = env.beginActivity("Trio phone request")
        defer { held.end() }
        // a remote command the sender also sent straight to the watch: one copy runs
        if let key = request.remoteCommandKey, let copy = await remoteCopyAnswer(key) {
            WatchLogger.shared.info(
                .treatments,
                "Phone request \(Self.name(request.treatment)): already had it straight from the sender"
            )
            send(WatchLoanMessage(epoch: epoch, kind: .treatmentResult(requestID: request.requestID, outcome: copy)))
            return
        }
        var answered = false
        await run(request, epoch: epoch) { outcome in
            guard !answered else { return }
            answered = true
            WatchLogger.shared.info(.treatments, "Phone request \(Self.name(request.treatment)): \(outcome)")
            self.send(WatchLoanMessage(epoch: epoch, kind: .treatmentResult(requestID: request.requestID, outcome: outcome)))
        }
    }

    /// - Parameter toPhone: false for a remote command that came straight from the sender: the phone isn't told it
    ///   arrived.
    func run(
        _ request: WatchLoanTreatmentRequest,
        epoch: Int64,
        toPhone: Bool = true,
        answer: @escaping (WatchLoanTreatmentOutcome) -> Void
    ) async {
        guard case let .holding(holding) = state, holding == epoch else {
            return answer(.refused(reason: String(
                localized: "Apple Watch does not control your pump right now. Nothing was done.",
                comment: "Refusal of a request from iPhone during Trio on Watch"
            )))
        }
        guard !request.isExpired(at: env.now()) else {
            return answer(.refused(reason: String(
                localized: "The request reached Apple Watch too late. Nothing was done.",
                comment: "Refusal of a request from iPhone during Trio on Watch"
            )))
        }
        if toPhone { send(WatchLoanMessage(epoch: epoch, kind: .treatmentReceived(requestID: request.requestID))) }
        let notSaved = String(
            localized: "Trio on Watch could not save it. Nothing was done.",
            comment: "Refusal of a request from iPhone during Trio on Watch"
        )
        switch request.treatment {
        case let .bolus(units, carbs):
            if let low = lowGlucoseBolusWarning(), low.shouldConfirm {
                return answer(.refused(reason: String(
                    localized: "\(low.message) Nothing was saved or given. To go ahead anyway, use your watch.",
                    comment: "Refusal of a bolus from iPhone; the value is the low-glucose warning"
                )))
            }
            // typed on the phone, not dialed in the pump's steps
            let rounded = pump.map { Decimal($0.roundToSupportedBolusVolume(units: units.nearestDouble)) } ?? units
            await requestBolus(units: rounded, carbs: carbs) { answer(self.bolusOutcomeForPhone(carbsSaved: $0)) }
        case let .carbs(grams, at):
            await addCarbs(grams, at: at) { answer($0 ? .done : .refused(reason: notSaved)) }
        case let .externalInsulin(units, carbs, at):
            await addExternalInsulin(units, carbs: carbs, at: at, id: request.requestID) { problem in
                answer(problem.map { .refused(reason: $0) } ?? .done)
            }
        case let .startAdjustment(kind, presetID):
            let notStarted = String(
                localized: "Apple Watch could not start it. Only presets that existed when Trio on Watch started can be used.",
                comment: "Refusal of a request from iPhone during Trio on Watch"
            )
            await startAdjustmentConfirmed(kind, presetID: presetID) { answer($0 ? .done : .refused(reason: notStarted)) }
        case .cancelOverride:
            await cancelOverride { answer($0 ? .done : .refused(reason: notSaved)) }
        case .cancelTempTarget:
            await cancelTempTarget { answer($0 ? .done : .refused(reason: notSaved)) }
        case .suspend:
            answer(Self.phoneOutcome(await suspendInsulin()))
        case .resume:
            answer(Self.phoneOutcome(await resumeInsulin()))
        case let .cancelBolus(startedAt):
            guard bolusDelivery?.isSame(startedAt: startedAt) == true else {
                return answer(.refused(reason: String(
                    localized: "That bolus is no longer running on Apple Watch. Nothing was done.",
                    comment: "Refusal of a bolus cancel from iPhone during Trio on Watch"
                )))
            }
            answer(await cancelBolus() ? .done : .refused(reason: String(
                localized: "The pump did not stop the bolus. It may still be running. Check your watch.",
                comment: "Refusal of a bolus cancel from iPhone during Trio on Watch"
            )))
        }
    }

    /// Once the watch decided. A bolus the watch would ask to confirm is refused, as is one under the low-glucose
    /// warning when the watch would ask there: the user confirmed on the phone only
    /// what the phone knew, so no prompt is left waiting on the watch.
    private func bolusOutcomeForPhone(carbsSaved: Bool) -> WatchLoanTreatmentOutcome {
        let reason: String
        switch bolus {
        case .accepted,
             .delivering,
             .done:
            return .done
        case .uncertain:
            return .unconfirmed
        case let .failed(text):
            reason = text
        case let .needsConfirmation(text):
            pendingBolus = nil
            bolus = .failed(text)
            reason = text
        case .cancelled,
             .idle,
             .requested:
            reason = String(localized: "The pump didn't take the bolus. Nothing was given.", comment: "Watch bolus failure")
        }
        guard carbsSaved else { return .refused(reason: reason) }
        return .refused(reason: String(
            localized: "Your carbs were saved, but no insulin was given. \(reason)",
            comment: "Refusal of a meal bolus from iPhone; the value is why the bolus was refused"
        ))
    }

    private static func phoneOutcome(_ outcome: CommandOutcome) -> WatchLoanTreatmentOutcome {
        switch outcome {
        case .confirmed: return .done
        case .uncertain: return .unconfirmed
        case .failed,
             .notSent:
            return .refused(reason: String(
                localized: "The pump didn't take the command. Nothing changed.",
                comment: "Refusal of a request from iPhone during Trio on Watch"
            ))
        }
    }

    static func name(_ treatment: WatchLoanTreatment) -> String {
        switch treatment {
        case let .bolus(units, carbs): return "bolus \(units) U, carbs \(carbs) g"
        case let .carbs(grams, _): return "carbs \(grams) g"
        case let .externalInsulin(units, carbs, _): return "external \(units) U, carbs \(carbs) g"
        case let .startAdjustment(kind, _): return "start \(kind.rawValue)"
        case .cancelOverride: return "cancel override"
        case .cancelTempTarget: return "cancel temp target"
        case .suspend: return "suspend"
        case .resume: return "resume"
        case .cancelBolus: return "cancel bolus"
        }
    }

    static func text(for rejection: BolusSafetyRejection) -> String {
        switch rejection {
        case let .exceedsMaxBolus(maxBolus):
            return String(
                localized: "More than your max bolus of \(WatchLoanAlerts.insulin(maxBolus)).",
                comment: "Watch bolus refusal; the value is an amount of insulin with its unit"
            )
        case .iobUnavailable:
            return String(localized: "Insulin on board can't be worked out right now.", comment: "Watch bolus refusal")
        case let .exceedsMaxIOB(_, maxIOB):
            return String(
                localized: "This would go over your max IOB of \(WatchLoanAlerts.insulin(maxIOB)).",
                comment: "Watch bolus refusal; the value is an amount of insulin with its unit"
            )
        case .recentBolusWithinWindow:
            return String(localized: "A bolus was given in the last few minutes.", comment: "Watch bolus refusal")
        }
    }
}

extension PumpManager {
    func suspendDelivery() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            suspendDelivery { error in error.map { done.resume(throwing: $0) } ?? done.resume() }
        }
    }

    func resumeDelivery() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            resumeDelivery { error in error.map { done.resume(throwing: $0) } ?? done.resume() }
        }
    }
}

import Foundation
import LoopKit

extension WatchLoanHost {
    enum CycleTrigger: String {
        case reading
        case phoneReading = "phone reading"
        case user
        case bolusFinished = "bolus finished"
    }

    /// How old a phone reading gets before it is used: the watch's own arrives within this. One that comes later is
    /// dropped as a copy.
    static let phoneReadingWait: TimeInterval = 25

    /// The phone's readings. One the watch's sensor also delivered is dropped; one it missed is used after
    /// `phoneReadingWait`, counted and logged, and loops like the watch's own.
    func receivePhoneReadings(_ readings: [BloodGlucose]) async {
        await loaded.value
        let known = Set(pendingPhoneReadings.map(\.dateString))
        pendingPhoneReadings += readings.filter { !known.contains($0.dateString) }
        await usePhoneReadings()
    }

    func usePhoneReadings() async {
        phoneReadingTimer?.cancel()
        guard let snapshot, readsGlucose else {
            pendingPhoneReadings = []
            return
        }
        let now = env.now()
        let newest = (snapshot.oref.glucose + records.snapshot.glucose).map(\.dateString).max() ?? .distantPast
        // the watch's own reading, or a newer one, already covers these
        pendingPhoneReadings.removeAll { $0.dateString.addingTimeInterval(-WatchLoopPolicy.glucoseFilterTime) <= newest }
        let due = pendingPhoneReadings.filter { now.timeIntervalSince($0.dateString) >= Self.phoneReadingWait }
        pendingPhoneReadings.removeAll { reading in due.contains { $0.dateString == reading.dateString } }

        if !due.isEmpty {
            let kept: [BloodGlucose]
            do {
                let records = records
                kept = try await WatchLoanFiles.io { try records.storeGlucose(due, newestKnown: newest) }
            } catch {
                WatchLogger.shared.error(.loop, "Storing the phone's glucose failed", error: error)
                return
            }
            if let latest = kept.max(by: { $0.dateString < $1.dateString }) {
                // a connect left waiting over several readings is rarely answered: ask for the sensor anew
                env.cgm?.recheckAcquisition()
                cycleInfo.phoneReadings = (cycleInfo.phoneReadings ?? 0) + kept.count
                saveCycleInfo()
                let times = kept.map { $0.dateString.formatted(date: .omitted, time: .shortened) }.joined(separator: ", ")
                WatchLogger.shared.warning(
                    .loop,
                    "The watch's sensor missed the reading at \(times): used the phone's (\(cycleInfo.phoneReadings ?? 0) in this loan)"
                )
                evaluateGlucoseAlarms(latest: latest, now: now)
                // an old one only fills the gap: the glucose check would stop a cycle on it
                if now.timeIntervalSince(latest.dateString) < 6 * 60 {
                    await runCycle(trigger: .phoneReading)
                }
            }
        }

        guard let next = pendingPhoneReadings.map(\.dateString).min() else { return }
        let wait = max(1, next.addingTimeInterval(Self.phoneReadingWait).timeIntervalSince(now))
        phoneReadingTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.usePhoneReadings()
        }
    }

    /// The CGM manager's new readings: store, check glucose alarms, then loop once.
    func receiveReadings(_ readings: [BloodGlucose]) async {
        await loaded.value
        guard let snapshot, readsGlucose else { return }
        let previous = (snapshot.oref.glucose + records.snapshot.glucose).map(\.dateString).max()
        let kept: [BloodGlucose]
        do {
            let records = records
            kept = try await WatchLoanFiles.io { try records.storeGlucose(readings, newestKnown: previous) }
        } catch {
            WatchLogger.shared.error(.loop, "Storing glucose failed", error: error)
            alerts.postNotSaved()
            return
        }
        guard let latest = kept.max(by: { $0.dateString < $1.dateString }) else { return }
        let now = env.now()
        noteSummary { summary in
            summary.readings += kept.count
            if let previous {
                summary.longestGapSeconds = max(summary.longestGapSeconds, Int64(latest.dateString.timeIntervalSince(previous)))
            }
        }
        if awaitingFirstReading {
            awaitingFirstReading = false
            WatchLogger.shared.info(
                .loop,
                "First watch CGM reading \(adoptedAt.map { "\(Self.seconds(since: $0, now: now)) s" } ?? "") after the adopt"
            )
        }
        let gap = previous.map { Int(latest.dateString.timeIntervalSince($0) / 60) }
        WatchLogger.shared.info(
            .loop,
            "CGM reading after \(Int(now.timeIntervalSince(latest.dateString))) s, gap \(gap.map { "\($0) min" } ?? "none")"
        )
        evaluateGlucoseAlarms(latest: latest, now: now)
        await runCycle(trigger: .reading)
    }

    /// The watch keeps the sensor, and its glucose alarms, until the loan is over: a stopped watch's user may be far
    /// from the phone. A superseded one isn't: the phone has the pod and its own alarms.
    var readsGlucose: Bool {
        switch state {
        case .holding,
             .returning:
            return true
        case let .stopped(_, reason):
            return reason != .superseded
        case .idle,
             .requesting:
            return false
        }
    }

    /// Holds background time for the whole cycle and gives it back on every path.
    func runCycle(trigger: CycleTrigger) async {
        let held = env.beginActivity("Trio loop cycle")
        await serially {
            self.activity = held
            let sent = self.batchesSent
            await self.cycle(trigger: trigger)
            if self.batchesSent == sent { await self.sendRecordsIfReachable() }
            self.activity = nil
        }
        // a suspended watch app leaves a queued batch until its next wake, and the phone's loop status goes stale
        await env.transport.awaitQueuedTransfers(upTo: 10)
        held.end()
        onCycleFinished?()
    }

    /// The algorithm runs off the main thread.
    nonisolated static func runOref(_ inputs: OrefInputs) async throws -> OrefRun.Outputs {
        try await Task.detached(priority: .userInitiated) { try OrefRun.run(inputs) }.value
    }

    /// One loop: restore checks, pump status, oref, gate, write-ahead, enact, record, alerts.
    private func cycle(trigger: CycleTrigger) async {
        guard case let .holding(epoch) = state, let pump, let snapshot else {
            WatchLogger.shared.debug(.loop, "Cycle skipped: not holding the pump")
            return
        }
        let start = env.now()
        isCycleRunning = true
        defer { isCycleRunning = false }
        WatchLogger.shared.info(.loop, "Cycle started (\(trigger.rawValue)), foreground \(env.isForeground())")

        // the kit refuses every session after another controller used the pod
        if pump.refusesSessions || pump.foreignSessionDetectedAt != nil {
            await process(.foreignPodSession)
            return
        }

        let lastSync = await pump.ensureCurrentPumpData()
        let statusRead = env.now()
        guard let lastSync, statusRead.timeIntervalSince(lastSync) <= WatchLoopPolicy.pumpStatusMaxAge else {
            WatchLogger.shared.warning(.loop, "Cycle stopped: no fresh pump status")
            noPodContact(now: statusRead)
            finish(
                start: start,
                confirmed: false,
                result: TrioOnWatchStatus.CycleResult.noPumpStatus(kind: Self.pumpKind(snapshot))
            )
            return
        }
        if pump.refusesSessions {
            await process(.foreignPodSession)
            return
        }
        guard await settleFinishedBolus(pump) else {
            WatchLogger.shared.warning(.loop, "Cycle stopped: the pump didn't answer whether its bolus finished")
            noPodContact(now: env.now())
            finish(
                start: start,
                confirmed: false,
                result: TrioOnWatchStatus.CycleResult.noPumpStatus(kind: Self.pumpKind(snapshot))
            )
            return
        }
        // as on the phone: the pump refuses a temp basal while it delivers a bolus. Not a failed cycle: the pump answered.
        if pump.status.bolusState != .noBolus {
            WatchLogger.shared.info(.loop, "Cycle skipped: a bolus is running")
            cycleSkippedForBolus = true
            cycleInfo.lastResult = TrioOnWatchStatus.CycleResult.bolusRunning
            saveCycleInfo()
            return
        }
        cycleSkippedForBolus = false

        if !intents.isEmpty {
            await resolveIntents()
        }
        let uncertain = pump.status.deliveryIsUncertain || !intents.isEmpty

        let glucoseDates = (snapshot.oref.glucose + records.snapshot.glucose).map(\.dateString)
        if let failure = LoopGlucoseGuard.check(
            lastHour: LoopGlucoseGuard.lastHour(glucoseDates, now: statusRead),
            now: statusRead
        ) {
            WatchLogger.shared.warning(.loop, "Cycle stopped: glucose check failed (\(failure))")
            finish(start: start, confirmed: false, result: TrioOnWatchStatus.CycleResult.glucose(failure))
            return
        }

        let now = env.now()
        let microBolusAllowed = WatchLoopPolicy.microBolusAllowed(inForeground: env.isForeground()) && !uncertain
        let bolusIncrement = snapshot.oref.preferences?.bolusIncrement ?? Preferences().bolusIncrement
        var inputs = WatchLoopInputs.orefInputs(
            snapshot: snapshot,
            records: records.loopRecords(bolusIncrement: bolusIncrement),
            now: now,
            currentTemp: currentTemp(pump.status.basalDeliveryState, now: now),
            autosens: cycleInfo.autosens,
            microBolusAllowed: microBolusAllowed,
            smoother: glucoseSmoother(for: snapshot)
        )
        // the phone books today's insulin before each determination
        let tdd = WatchLoopInputs.tddRow(inputs, roundToSupportedBasalRate: pump.roundToSupportedBasalRate)
        do {
            let records = records
            try await WatchLoanFiles.io { try records.storeTDD(tdd) }
        } catch {
            WatchLogger.shared.warning(.loop, "Storing the TDD row failed", error: error)
        }
        inputs.tddHistory = OrefInputs.tddHistory(inputs.tddHistory + [tdd], now: now)

        let orefStart = env.now()
        let outputs: OrefRun.Outputs
        do {
            outputs = try await Self.runOref(inputs)
        } catch {
            WatchLogger.shared.error(.loop, "Cycle stopped: oref failed", error: error)
            finish(start: start, confirmed: false, result: TrioOnWatchStatus.CycleResult.algorithmFailed)
            return
        }
        guard let determination = outputs.determination else {
            WatchLogger.shared.error(.loop, "Cycle stopped: no determination")
            finish(start: start, confirmed: false, result: TrioOnWatchStatus.CycleResult.algorithmFailed)
            return
        }
        lastOutputs = outputs
        if cycleInfo.autosens == nil { cycleInfo.autosens = outputs.autosens }
        WatchLogger.shared.info(
            .loop,
            "Determination in \(Self.seconds(since: orefStart, now: env.now())) s, SMB \(microBolusAllowed ? "allowed" : "off"): eventual BG \(determination.eventualBG.map { "\($0) mg/dL" } ?? "none"), temp basal \(determination.rate.map { "\($0) U/h for \(determination.duration ?? 0) min" } ?? "none"), SMB \(determination.units ?? 0) U"
        )
        evaluateDeterminationAlarms(determination, now: now)

        let plan = WatchDosingGate.plan(
            automation: inputs.dosingMode.automation,
            rate: determination.rate,
            durationMinutes: determination.duration,
            units: determination.units,
            scheduledBasal: outputs.profile.currentBasal ?? 0,
            suspended: pump.status.basalDeliveryState?.isSuspended ?? false,
            deliveryUncertain: uncertain
        )
        var confirmed = plan.heldBack.allSatisfy { $0 == .pumpSuspended }
        if !plan.heldBack.isEmpty {
            WatchLogger.shared.warning(.loop, "Held back: \(plan.heldBack.map { "\($0)" }.joined(separator: ", "))")
        }
        var tempOutcome: CommandOutcome?
        var bolusOutcome: CommandOutcome?
        if let temp = plan.tempBasal {
            WatchLogger.shared.info(.loop, "Command starts \(Self.seconds(since: start, now: env.now())) s after the wake")
            tempOutcome = await command(.tempBasal(unitsPerHour: temp.unitsPerHour, minutes: temp.minutes))
            confirmed = tempOutcome == .confirmed && confirmed
        }
        // as on the phone: the SMB was sized with this temp basal, so without it none is sent
        let tempFailed = tempOutcome.map { $0 != .confirmed } ?? false
        if plan.bolus != nil, tempFailed {
            WatchLogger.shared.warning(.loop, "SMB not sent: the temp basal before it wasn't confirmed")
        }
        if let units = plan.bolus, !tempFailed {
            bolusOutcome = await command(.bolus(units: units, automatic: true))
            confirmed = bolusOutcome == .confirmed && confirmed
        }
        if plan.tempBasal == nil, plan.bolus == nil {
            await readPodAheadOfNextWake(pump)
        }
        releasePodLinkInBackground(pump)

        updateLoopStatus(outputs, pump: pump)
        finish(start: start, confirmed: confirmed, result: TrioOnWatchStatus.CycleResult.enacted(
            plan,
            tempConfirmed: tempOutcome.map { $0 == .confirmed },
            bolusConfirmed: bolusOutcome.map { $0 == .confirmed }
        ))
        checkBattery()
        await sendRecords(epoch: epoch)
        uploadDeviceStatus(
            determination,
            enacted: (plan.tempBasal != nil || plan.bolus != nil) && confirmed,
            dosingMode: inputs.dosingMode.rawValue
        )

        // the heaviest stage runs after the commands, on its 30-minute cadence
        if !OrefRun.isAutosensFresh(cycleInfo.autosens, now: now) {
            var fresh = inputs
            fresh.autosens = nil
            if let computed = try? await Self.runOref(fresh).autosens {
                cycleInfo.autosens = computed
                saveCycleInfo()
                WatchLogger.shared.info(.loop, "Autosens updated after enactment, ratio \(computed.ratio)")
            }
        }
    }

    /// The phone's current-temp rule (`APSManager.fetchCurrentTempBasal`) on the pump's own state; between states,
    /// the newest temp basal in the history.
    func currentTemp(_ state: PumpManagerStatus.BasalDeliveryState?, now: Date) -> TempBasal {
        switch state {
        case let .tempBasal(dose):
            let minutes = max(0, Int((dose.endDate.timeIntervalSince1970 - now.timeIntervalSince1970) / 60))
            return TempBasal(duration: minutes, rate: Decimal(dose.unitsPerHour), temp: .absolute, timestamp: now)
        case .active,
             .pumpInoperable:
            return TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: now)
        default:
            let bolusIncrement = snapshot?.oref.preferences?.bolusIncrement ?? Preferences().bolusIncrement
            let history = (snapshot?.oref.pumpHistory ?? []) + records.loopRecords(bolusIncrement: bolusIncrement).pumpHistory
            return WatchLoopInputs.fallbackTemp(history, now: now)
        }
    }

    /// Read the pod in a background wake that sent nothing, so the next temp change needs no status read first.
    /// Long wakes count toward the watchOS limit that cuts the app's Bluetooth links.
    private func readPodAheadOfNextWake(_ pump: LoanPump) async {
        guard !env.isForeground(), activity?.isExpired != true, case .holding = state,
              !pump.refusesSessions, pump.foreignSessionDetectedAt == nil
        else { return }
        let before = pump.lastSync
        let synced = await withCheckedContinuation { (continuation: CheckedContinuation<Date?, Never>) in
            pump.readStatusIfOlder(than: WatchLoopPolicy.quietWakeStatusAge) { continuation.resume(returning: $0) }
        }
        if synced != before {
            WatchLogger.shared.info(.loop, "Quiet wake: pod status read ahead of the next wake")
        }
    }

    /// Nothing more goes to the pod this wake, so in the background drop its link instead of idling through the kit's hold.
    private func releasePodLinkInBackground(_ pump: LoanPump) {
        guard !env.isForeground() else { return }
        pump.releaseLink()
    }

    private func finish(start: Date, confirmed: Bool, result: String) {
        noteSummary { summary in
            summary.cycles += 1
            if confirmed { summary.confirmed += 1 }
        }
        let now = env.now()
        cycleInfo.lastCycleAt = now
        cycleInfo.lastResult = result
        if confirmed, now.timeIntervalSince(cycleInfo.lastCountedLoopAt ?? .distantPast) >= Self.countedSpacing {
            cycleInfo.confirmedLoops = (cycleInfo.confirmedLoops ?? 0) + 1
            cycleInfo.lastCountedLoopAt = now
        }
        if confirmed {
            cycleInfo.lastConfirmedCycleAt = now
            cycleInfo.podContactFailures = 0
            cycleInfo.podLinkNoticeShown = false
            alerts.armNotLooping(after: now, now: now)
        }
        saveCycleInfo()
        loop.lastCycleAt = cycleInfo.lastCycleAt
        loop.lastConfirmedCycleAt = cycleInfo.lastConfirmedCycleAt
        WatchLogger.shared.info(
            .loop,
            "Cycle finished in \(Self.seconds(since: start, now: now)) s, \(confirmed ? "pump state confirmed" : "not confirmed")"
        )
    }

    /// Two cycles in a row without the pod and 5 minutes without a confirmed cycle: tell the user once.
    private func noPodContact(now: Date) {
        cycleInfo.podContactFailures += 1
        let since = cycleInfo.lastConfirmedCycleAt ?? cycleInfo.holdingSince ?? now
        guard cycleInfo.podContactFailures >= 2, now.timeIntervalSince(since) >= WatchLoopPolicy.podLinkNoticeDelay,
              !cycleInfo.podLinkNoticeShown
        else { return }
        cycleInfo.podLinkNoticeShown = true
        alerts.postPodUnreachable(phoneReachable: env.transport.isReachable)
    }

    func saveCycleInfo() {
        let (files, info) = (env.files, cycleInfo)
        WatchLoanFiles.later("the cycle info") { try files.save(info, to: .cycle) }
    }

    private func updateLoopStatus(_ outputs: OrefRun.Outputs, pump: LoanPump) {
        loop.iob = outputs.iob.first?.iob
        loop.cob = outputs.meal?.mealCOB
        loop.eventualGlucose = outputs.determination?.eventualBG
        loop.reason = outputs.determination?.reason
        if let iob = loop.iob {
            let date = outputs.determination?.deliverAt ?? env.now()
            loop.iobCobHistory = loop.iobCobHistory.filter { date.timeIntervalSince($0.date) < 24 * 60 * 60 } + [
                WatchIobCobPoint(
                    date: date,
                    iob: Double(truncating: iob as NSNumber),
                    cob: Double(truncating: (loop.cob ?? 0) as NSNumber)
                )
            ]
        }
        loop.forecast = outputs.determination?.predictions.map { predictions in
            TrioOnWatchStatus.Forecast(
                start: outputs.determination?.deliverAt ?? env.now(),
                lines: ["iob": predictions.iob, "zt": predictions.zt, "cob": predictions.cob, "uam": predictions.uam]
                    .compactMapValues { $0.map { Array($0.prefix(24)) } }
                    .filter { !$0.value.isEmpty }
            )
        }
        if case let .tempBasal(dose) = pump.status.basalDeliveryState {
            loop.tempBasalRate = Decimal(dose.unitsPerHour)
            loop.tempBasalEndsAt = dose.endDate
        } else {
            loop.tempBasalRate = nil
            loop.tempBasalEndsAt = nil
        }
        loop.pumpSuspended = pump.status.basalDeliveryState?.isSuspended ?? false
        if !loop.pumpSuspended { cancelSuspendReminders() }
    }

    static func seconds(since start: Date, now: Date) -> String {
        String(format: "%.1f", now.timeIntervalSince(start))
    }

    // MARK: - Commands

    enum CommandOutcome: Equatable {
        case confirmed
        /// Refused before anything was written or sent.
        case notSent
        /// The pump refused it; nothing was given.
        case failed
        /// The pump didn't confirm; its intent stays until it settles.
        case uncertain
    }

    /// Writes an intent, then sends. A failed write sends nothing. Each command adds its own intent; while one is
    /// unresolved, nothing that adds insulin is sent.
    @discardableResult func command(_ kind: WatchDoseIntent.Kind) async -> CommandOutcome {
        // End cancels the temp after `returning` is saved and before the release; nothing else runs then
        let epoch: Int64
        switch state {
        case let .holding(holding): epoch = holding
        case let .returning(returning) where kind == .tempBasal(unitsPerHour: 0, minutes: 0): epoch = returning
        default: return .notSent
        }
        guard let pump else { return .notSent }
        if activity?.isExpired == true {
            WatchLogger.shared.warning(.loop, "Command \(Self.name(kind)) not started: the wake ran out of time")
            return .notSent
        }
        let addsInsulin = addsInsulin(kind)
        if addsInsulin, !intents.isEmpty {
            WatchLogger.shared.warning(.loop, "Command \(Self.name(kind)) not sent: an earlier command is unconfirmed")
            return .notSent
        }
        let pending = WatchDoseIntent(
            id: UUID(),
            kind: kind,
            createdAt: env.now(),
            epoch: epoch,
            addsInsulin: addsInsulin,
            deliveredBefore: pump.deliveredUnits?.units
        )
        // the command waits for the write: nothing is sent before its intent is on disk
        guard await saveIntents(intents + [pending]) else {
            WatchLogger.shared.error(.loop, "Command \(Self.name(kind)) not sent: saving its intent failed")
            alerts.postNotSaved()
            return .notSent
        }
        let sentAt = env.now()
        do {
            switch kind {
            case let .tempBasal(rate, minutes):
                try await pump.enactTempBasal(
                    doseId: pending.id,
                    unitsPerHour: rate.nearestDouble,
                    for: TimeInterval(minutes * 60)
                )
            case let .bolus(units, automatic):
                try await pump.enactBolus(
                    doseId: pending.id,
                    units: units.nearestDouble,
                    activationType: automatic ? .automatic : .manualRecommendationAccepted
                )
            case .suspend:
                try await pump.suspendDelivery()
            case .resume:
                try await pump.resumeDelivery()
            }
        } catch {
            if pump.status.deliveryIsUncertain {
                WatchLogger.shared.error(.loop, "Command \(Self.name(kind)) unconfirmed; kept for the next cycle", error: error)
                return .uncertain
            }
            WatchLogger.shared.warning(.loop, "Command \(Self.name(kind)) failed", error: error)
            await settle([pending.id])
            return .failed
        }
        WatchLogger.shared.info(.loop, "Command \(Self.name(kind)) confirmed in \(Self.seconds(since: sentAt, now: env.now())) s")
        await settle([pending.id])
        return .confirmed
    }

    private func addsInsulin(_ kind: WatchDoseIntent.Kind) -> Bool {
        switch kind {
        case .bolus: return true
        case let .tempBasal(rate, _): return rate > (lastOutputs?.profile.currentBasal ?? 0)
        // resume restores the scheduled basal: a pending intent must never keep the pump suspended
        case .resume,
             .suspend: return false
        }
    }

    /// Saves the whole list; the in-memory list follows only once it is on disk.
    private func saveIntents(_ list: [WatchDoseIntent]) async -> Bool {
        let files = env.files
        do {
            try await WatchLoanFiles.io {
                if list.isEmpty { try files.remove(.intent) } else { try files.save(list, to: .intent) }
            }
            intents = list
            return true
        } catch {
            WatchLogger.shared.error(.loop, "Saving the command intents failed", error: error)
            return false
        }
    }

    /// A failed save keeps them, so the next cycle settles them again.
    private func settle(_ ids: Set<UUID>) async {
        _ = await saveIntents(intents.filter { !ids.contains($0.id) })
    }

    /// Settles commands left from earlier wakes: by the kit, by the odometer, or booked as delivered. The kit's own
    /// dose records arrive through its delegate, so those calls are waited for first.
    func resolveIntents() async {
        guard !intents.isEmpty, let pump else { return }
        await pump.delegateCallsFinished()
        let uncertain = pump.status.deliveryIsUncertain
        if !uncertain, intents.contains(where: { $0.deliveredBefore != nil }) {
            _ = await pump.refreshDeliveredUnits()
            await pump.delegateCallsFinished()
        }
        var settled = Set<UUID>()
        for pending in intents {
            let resolution = pending.resolve(
                kitUncertain: uncertain,
                kitBookedIt: records.kitRecorded(pending),
                deliveredNow: pump.deliveredUnits?.units,
                pulseUnits: pump.deliveryPulseUnits
            )
            switch resolution {
            case nil:
                WatchLogger.shared.warning(.loop, "Earlier command \(Self.name(pending.kind)) still unconfirmed")
            case .notDelivered,
                 .settledByKit:
                WatchLogger.shared.info(.loop, "Earlier command \(Self.name(pending.kind)) settled: \(resolution!)")
                settled.insert(pending.id)
            case .bookAsDelivered:
                do {
                    let records = records
                    try await WatchLoanFiles.io { try records.book(pending) }
                } catch {
                    WatchLogger.shared.error(.loop, "Booking the unconfirmed command failed; kept", error: error)
                    alerts.postNotSaved()
                    continue
                }
                WatchLogger.shared.warning(.loop, "Earlier command \(Self.name(pending.kind)) booked as delivered")
                alerts.postBookedIntent()
                settled.insert(pending.id)
            }
        }
        if !settled.isEmpty { await settle(settled) }
    }

    static func name(_ kind: WatchDoseIntent.Kind) -> String {
        switch kind {
        case let .tempBasal(rate, minutes): return "temp basal \(rate) U/h for \(minutes) min"
        case let .bolus(units, automatic): return "\(automatic ? "SMB" : "bolus") \(units) U"
        case .suspend: return "suspend"
        case .resume: return "resume"
        }
    }

    // MARK: - Glucose alarms

    private func evaluateGlucoseAlarms(latest: BloodGlucose, now: Date) {
        guard let snapshot, let value = latest.glucose ?? latest.sgv else { return }
        var firing = cycleInfo.firingGlucoseAlarms
        // the phone's readings and the watch's own can share a date; one per date
        let byDate = (snapshot.oref.glucose + records.snapshot.glucose).reduce(into: [Date: Int]()) { result, reading in
            if let mgDL = reading.glucose ?? reading.sgv { result[reading.dateString] = mgDL }
        }
        let recent = byDate.map { (date: $0.key, glucose: Decimal($0.value)) }.sorted { $0.date > $1.date }
        let actions = GlucoseAlarmEvaluation.evaluateReading(
            latestMgDL: Decimal(value),
            rateMgDLPer5Minutes: GlucoseAlarmEvaluation.rateMgDLPer5Minutes(readings: recent),
            alarms: alarmsHonoringSnooze(snapshot.glucoseAlarms),
            configuration: snapshot.glucoseAlarmConfiguration,
            firing: &firing,
            now: now,
            timeZone: snapshot.timeZone ?? env.timeZone()
        )
        cycleInfo.firingGlucoseAlarms = firing
        alerts.apply(actions, units: snapshot.bolusCalculator.units)
        saveCycleInfo()
    }

    private func evaluateDeterminationAlarms(_ determination: Determination, now: Date) {
        guard let snapshot else { return }
        var firing = cycleInfo.firingGlucoseAlarms
        let zone = snapshot.timeZone ?? env.timeZone()
        var actions = GlucoseAlarmEvaluation.evaluateForecast(
            determination,
            alarms: alarmsHonoringSnooze(snapshot.glucoseAlarms),
            configuration: snapshot.glucoseAlarmConfiguration,
            firing: &firing,
            now: now,
            timeZone: zone
        )
        actions += GlucoseAlarmEvaluation.evaluateCarbsRequired(
            determination.carbsReq,
            alarms: alarmsHonoringSnooze(snapshot.glucoseAlarms),
            configuration: snapshot.glucoseAlarmConfiguration,
            firing: &firing,
            now: now,
            timeZone: zone
        )
        cycleInfo.firingGlucoseAlarms = firing
        alerts.apply(actions, units: snapshot.bolusCalculator.units)
    }

    // MARK: - Battery, records

    private func checkBattery() {
        guard let level = env.batteryLevel() else { return }
        cycleInfo.batteryNotice = alerts.postBattery(level: level, previousNotice: cycleInfo.batteryNotice)
        saveCycleInfo()
    }

    /// Queues what wasn't sent yet, and again what a reachable phone left unacknowledged. `everything` before a hand-back
    /// or stop: sent live, those would overtake batches still queued.
    func sendRecords(epoch: Int64, everything: Bool = false) async {
        do {
            let (records, now) = (records, env.now())
            let resend: WatchLoanRecordStore.Resend = everything ? .all : env.transport.isReachable ? .stale : .none
            let batches = try await WatchLoanFiles.io { try records.nextBatches(epoch: epoch, now: now, resend: resend) }
            for var batch in batches {
                batch.lastLoopAt = cycleInfo.lastConfirmedCycleAt
                batch.loopStatus = loopStatusForPhone()
                batch.smootherState = smootherState
                batch.bolus = bolusDelivery
                let data = try batch.encoded()
                env.transport.send([WatchLoanWireKey.records: data])
                // the same records to Nightscout, from the watch, while it holds the pump (once per batch)
                if case .holding = state {
                    WatchLoanNightscoutUploader.shared.upload(batch)
                }
                batchesSent += 1
                WatchLogger.shared.info(
                    .connectivity,
                    "Record batch queued: \(batch.pumpEvents.count) pump events, \(batch.glucose.count) readings, \(data.count) bytes"
                )
            }
        } catch {
            WatchLogger.shared.warning(.connectivity, "Record batch not sent", error: error)
        }
    }

    /// This loop as a Nightscout device status, from the watch (`WatchLoanNightscout.deviceStatus`).
    private func uploadDeviceStatus(_ determination: Determination, enacted: Bool, dosingMode: String) {
        guard let status = loopStatusForPhone() else { return }
        let battery = env.batteryLevel().map { Int(($0 * 100).rounded()) }
        WatchLoanNightscoutUploader.shared.upload(WatchLoanNightscout.deviceStatus(
            determination: determination,
            enacted: enacted,
            units: snapshot?.bolusCalculator.units ?? .mgdL,
            at: status.at,
            iob: status.iob,
            reservoir: status.reservoirAboveReadingLimit ? nil : status.reservoir,
            suspended: status.insulinSuspended,
            bolusing: bolusDelivery != nil,
            dosingMode: dosingMode,
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown",
            watchBattery: battery
        ))
    }

    /// Between cycles, and after a cycle that stopped early: a reachable phone gets what changed right away.
    func sendRecordsIfReachable() async {
        guard case let .holding(epoch) = state, env.transport.isReachable else { return }
        await sendRecords(epoch: epoch)
    }

    /// After a loan nothing else sends: what the phone hasn't acknowledged goes again once it is in reach.
    func phoneBecameReachable() async {
        await serially {
            switch self.state {
            case .idle,
                 .stopped:
                guard self.records.hasStaleBatch(at: self.env.now()) else { return }
                await self.sendRecords(epoch: self.records.snapshot.epoch)
            case .holding,
                 .requesting,
                 .returning:
                return
            }
        }
    }
}

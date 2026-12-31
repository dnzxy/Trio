import Foundation
import LoopKit

/// What the watch recorded during a loan, kept for oref and sent to the phone until it acknowledges. Pump events follow
/// the phone's pump history rules (`WatchLoopInputs.store`). Called from the kit's queue and the file queue.
final class WatchLoanRecordStore {
    struct Contents: Codable {
        var epoch: Int64 = 0
        var pulseUnits: Double = 0.05
        var pumpEvents: [String: WatchLoanStoredPumpEvent] = [:]
        var glucose: [BloodGlucose] = []
        var carbs: [CarbsEntry] = []
        var acknowledgedGlucose: Set<String> = []
        var acknowledgedCarbs: Set<String> = []
        var tddHistory: [OrefInputs.TDDRow] = []
        /// `tddKey` of the rows the phone has; optional so records saved before it still load.
        var acknowledgedTDD: Set<String>? = nil
        var overrideChange: WatchLoanAdjustmentChange?
        var tempTargetChange: WatchLoanAdjustmentChange?
        /// Batches sent and not acknowledged yet; optional so records saved before it still load.
        var pending: [PendingBatch]? = nil
        /// The record keys of the batches sent lately, by batch ID, for when the watch's own upload of each to
        /// Nightscout finished (`WatchLoanNightscoutUploader.treatmentsUploadedAt`, `remoteGuardRecords`).
        var sentBatches: [String: SentBatch]? = nil
    }

    struct SentBatch: Codable {
        let keys: [String]
        let sentAt: Date
    }

    /// Enough for the remote treatment guard's 6 hours of doses and carbs.
    static let keptSentBatches = 200

    struct PendingBatch: Codable {
        let id: UUID
        let keys: [String]
        var sentAt: Date
    }

    /// Which batches go again. They keep their ID, so the phone stores a batch that arrives twice once.
    enum Resend {
        case none
        /// Unacknowledged for `resendAfter`.
        case stale
        case all
    }

    static let resendAfter: TimeInterval = 5 * 60
    /// Records per batch. WatchConnectivity refuses a payload over 64 KB, which one batch of a long loan would exceed.
    static let batchSize = 50

    private let files: WatchLoanFiles
    private let lock = NSLock()
    private var contents: Contents

    init(files: WatchLoanFiles) {
        self.files = files
        contents = Contents()
    }

    /// Reads the saved records; on the file queue.
    func load() {
        do {
            let saved = try files.load(Contents.self, from: .records) ?? Contents()
            lock.withLock { contents = saved }
        } catch {
            WatchLogger.shared.error(.loop, "Watch records can't be read; starting empty", error: error)
        }
    }

    var snapshot: Contents { lock.withLock { contents } }

    /// A new loan starts with no records.
    func reset(epoch: Int64, pulseUnits: Double) throws {
        try mutate { $0 = Contents(epoch: epoch, pulseUnits: pulseUnits) }
    }

    private func mutate<T>(_ change: (inout Contents) -> T) throws -> T {
        try lock.withLock {
            var updated = contents
            let result = change(&updated)
            try files.save(updated, to: .records)
            contents = updated
            return result
        }
    }

    // MARK: - Pump events

    func storePumpEvents(_ events: [NewPumpEvent], replacePendingEvents: Bool, at now: Date) throws {
        try mutate { contents in
            WatchLoopInputs.store(
                events,
                into: &contents.pumpEvents,
                replacePendingEvents: replacePendingEvents,
                at: now,
                pulseUnits: contents.pulseUnits
            )
        }
    }

    /// Books the dose of a command whose outcome stayed unknown, tagged so it is never mistaken for the kit's record.
    func book(_ intent: WatchDoseIntent) throws {
        let raw = Data("trio-watch-intent-\(intent.id.uuidString)".utf8)
        let dose: DoseEntry
        switch intent.kind {
        case let .bolus(units, automatic):
            let value = Double(truncating: units as NSNumber)
            dose = DoseEntry(
                type: .bolus,
                startDate: intent.createdAt,
                endDate: intent.createdAt,
                value: value,
                unit: .units,
                doseId: nil,
                deliveredUnits: value,
                automatic: automatic
            )
        case let .tempBasal(rate, minutes):
            dose = DoseEntry(
                type: .tempBasal,
                startDate: intent.createdAt,
                endDate: intent.createdAt.addingTimeInterval(TimeInterval(minutes * 60)),
                value: Double(truncating: rate as NSNumber),
                unit: .unitsPerHour,
                doseId: nil,
                automatic: true
            )
        case .resume,
             .suspend:
            return
        }
        let event = NewPumpEvent(date: intent.createdAt, dose: dose, raw: raw, title: "Unconfirmed command booked as delivered")
        guard let key = event.dose?.syncIdentifier, let booked = event.dose else { return }
        try mutate { contents in
            contents.pumpEvents[key] = WatchLoanStoredPumpEvent(
                record: .init(date: event.date, raw: raw, title: event.title, dose: booked),
                storedAt: intent.createdAt,
                bookedIntent: true,
                acknowledged: false
            )
        }
    }

    /// Insulin the pump didn't give, with the carbs entered next to it: both or neither. The same `id` is stored once.
    func storeExternalInsulin(
        units: Decimal,
        at date: Date,
        id: UUID,
        carbs: CarbsEntry?,
        now: Date
    ) throws {
        let raw = Data("trio-watch-external-\(id.uuidString)".utf8)
        let dose = DoseEntry(
            type: .bolus,
            startDate: date,
            value: units.nearestDouble,
            unit: .units,
            doseId: nil,
            deliveredUnits: units.nearestDouble,
            automatic: false,
            manuallyEntered: true
        )
        let event = NewPumpEvent(date: date, dose: dose, raw: raw, title: "External insulin")
        guard let external = event.dose, let key = external.syncIdentifier else { throw WatchLoanHostError.notStored }
        try mutate { contents in
            guard contents.pumpEvents[key] == nil else { return }
            contents.pumpEvents[key] = WatchLoanStoredPumpEvent(
                record: .init(date: date, raw: raw, title: event.title, dose: external),
                storedAt: now,
                bookedIntent: false,
                acknowledged: false
            )
            if let carbs { contents.carbs.insert(carbs, at: 0) }
        }
    }

    /// Whether the kit recorded this command's dose.
    func kitRecorded(_ intent: WatchDoseIntent) -> Bool {
        lock.withLock {
            contents.pumpEvents.values
                .contains { !$0.bookedIntent && intent.matches($0.record.dose, pulseUnits: contents.pulseUnits) }
        }
    }

    // MARK: - Glucose, carbs, TDD, adjustments

    /// Keeps readings at least the phone's filter time after the newest one known. Returns the ones kept.
    @discardableResult func storeGlucose(_ readings: [BloodGlucose], newestKnown: Date?) throws -> [BloodGlucose] {
        try mutate { contents in
            var last = max(newestKnown ?? .distantPast, contents.glucose.map(\.dateString).max() ?? .distantPast)
            var kept: [BloodGlucose] = []
            for reading in readings.sorted(by: { $0.dateString < $1.dateString })
                where reading.dateString.addingTimeInterval(-WatchLoopPolicy.glucoseFilterTime) > last
            {
                kept.append(reading)
                last = reading.dateString
            }
            contents.glucose.insert(contentsOf: kept.reversed(), at: 0)
            return kept
        }
    }

    func storeCarbs(_ entry: CarbsEntry) throws {
        try mutate { $0.carbs.insert(entry, at: 0) }
    }

    func storeTDD(_ row: OrefInputs.TDDRow) throws {
        try mutate { $0.tddHistory.append(row) }
    }

    static func tddKey(_ row: OrefInputs.TDDRow) -> String {
        "tdd:\(row.date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0)"
    }

    func cancelOverride(at date: Date) throws {
        try mutate { $0.overrideChange = WatchLoanAdjustmentChange(id: UUID(), kind: .override, at: date) }
    }

    func startAdjustment(_ kind: WatchLoanAdjustmentChange.Kind, presetID: String, name: String, at date: Date) throws {
        let change = WatchLoanAdjustmentChange(id: UUID(), kind: kind, presetID: presetID, presetName: name, at: date)
        try mutate { contents in
            switch kind {
            case .override: contents.overrideChange = change
            case .tempTarget: contents.tempTargetChange = change
            }
        }
    }

    func cancelTempTarget(at date: Date) throws {
        try mutate { $0.tempTargetChange = WatchLoanAdjustmentChange(id: UUID(), kind: .tempTarget, at: date) }
    }

    // MARK: - For oref

    func loopRecords(bolusIncrement: Decimal) -> WatchLoopRecords {
        let contents = snapshot
        var records = WatchLoopRecords()
        records.pumpHistory = contents.pumpEvents.values
            .sorted { $0.record.date > $1.record.date }
            .flatMap {
                WatchLoopInputs.pumpHistoryEvents($0.record.newPumpEvent, storedAt: $0.storedAt, bolusIncrement: bolusIncrement)
            }
        records.glucose = contents.glucose
        records.carbs = contents.carbs
        records.tddHistory = contents.tddHistory
        records.overrideChange = contents.overrideChange
        records.tempTargetChange = contents.tempTargetChange
        return records
    }

    // MARK: - To the phone

    /// Everything not sent yet, oldest first: finalized doses, readings, carbs and TDD rows. The last batch goes even
    /// without records, for the running temp and the loop status. The running temp is shown, not stored.
    func nextBatches(epoch: Int64, now: Date, resend: Resend) throws -> [WatchLoanRecordBatch] {
        try mutate { contents in
            var pending = contents.pending ?? []
            var ids: [(id: UUID, keys: [String])] = []
            for index in pending.indices where resend == .all || (resend == .stale && Self.isStale(pending[index], at: now)) {
                pending[index].sentAt = now
                ids.append((pending[index].id, pending[index].keys))
            }
            let sent = Set(pending.flatMap(\.keys))
            let unsent = Self.unacknowledged(contents).filter { !sent.contains($0.key) }
                .sorted { $0.date < $1.date }
                .map(\.key)
            for start in stride(from: 0, to: max(unsent.count, 1), by: Self.batchSize) {
                let keys = Array(unsent.dropFirst(start).prefix(Self.batchSize))
                let id = UUID()
                ids.append((id, keys))
                if !keys.isEmpty { pending.append(PendingBatch(id: id, keys: keys, sentAt: now)) }
            }
            contents.pending = pending
            var sentBatches = contents.sentBatches ?? [:]
            for (id, keys) in ids {
                let treatments = keys.filter { !$0.hasPrefix("glucose:") && !$0.hasPrefix("tdd:") }
                guard !treatments.isEmpty, sentBatches[id.uuidString] == nil else { continue }
                sentBatches[id.uuidString] = SentBatch(keys: treatments, sentAt: now)
            }
            if sentBatches.count > Self.keptSentBatches {
                let newest = sentBatches.sorted { $0.value.sentAt > $1.value.sentAt }.prefix(Self.keptSentBatches)
                sentBatches = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
            }
            contents.sentBatches = sentBatches
            return ids.map { Self.batch($0.id, keys: Set($0.keys), of: contents, epoch: epoch, now: now) }
        }
    }

    /// Whether the phone has had time to acknowledge a batch and hasn't.
    func hasStaleBatch(at now: Date) -> Bool {
        (snapshot.pending ?? []).contains { Self.isStale($0, at: now) }
    }

    private static func isStale(_ batch: PendingBatch, at now: Date) -> Bool {
        now.timeIntervalSince(batch.sentAt) >= resendAfter
    }

    private static func unacknowledged(_ contents: Contents) -> [(key: String, date: Date)] {
        contents.pumpEvents.filter { !$0.value.acknowledged && !$0.value.record.dose.isMutable }
            .map { ($0.key, $0.value.record.date) }
            + contents.carbs.filter { !contents.acknowledgedCarbs.contains($0.id ?? "") }.map { (carbsKey($0), $0.createdAt) }
            + contents.glucose.filter { !contents.acknowledgedGlucose.contains($0.id) }.map { (glucoseKey($0), $0.dateString) }
            + contents.tddHistory.filter { !(contents.acknowledgedTDD ?? []).contains(tddKey($0)) }
            .map { (tddKey($0), $0.date ?? .distantPast) }
    }

    private static func batch(
        _ id: UUID,
        keys: Set<String>,
        of contents: Contents,
        epoch: Int64,
        now: Date
    ) -> WatchLoanRecordBatch {
        WatchLoanRecordBatch(
            version: WatchLoanRecordBatch.currentVersion,
            batchID: id,
            epoch: epoch,
            sentAt: now,
            pumpEvents: contents.pumpEvents.filter { keys.contains($0.key) }.values.map(\.record).sorted { $0.date < $1.date },
            runningTemp: contents.pumpEvents.values.map(\.record.dose)
                .first { $0.isMutable && $0.type == .tempBasal && $0.endDate > now },
            carbs: contents.carbs.filter { keys.contains(carbsKey($0)) },
            deletedCarbIDs: [],
            glucose: contents.glucose.filter { keys.contains(glucoseKey($0)) },
            adjustmentChanges: [contents.overrideChange, contents.tempTargetChange].compactMap { $0 },
            tddRows: contents.tddHistory.filter { keys.contains(tddKey($0)) }
        )
    }

    private static func carbsKey(_ entry: CarbsEntry) -> String { "carbs:\(entry.id ?? "")" }
    private static func glucoseKey(_ reading: BloodGlucose) -> String { "glucose:\(reading.id)" }

    func acknowledge(_ ack: WatchLoanRecordAck, now: Date) throws {
        try mutate { contents in
            guard let index = contents.pending?.firstIndex(where: { $0.id == ack.batchID }),
                  let batch = contents.pending?.remove(at: index) else { return }
            for key in batch.keys {
                if key.hasPrefix("carbs:") {
                    contents.acknowledgedCarbs.insert(String(key.dropFirst(6)))
                } else if key.hasPrefix("glucose:") {
                    contents.acknowledgedGlucose.insert(String(key.dropFirst(8)))
                } else if key.hasPrefix("tdd:") {
                    contents.acknowledgedTDD = (contents.acknowledgedTDD ?? []).union([key])
                } else {
                    contents.pumpEvents[key]?.acknowledged = true
                }
            }
            // acknowledged records older than the retention window are only needed by the phone now
            let cutoff = now.addingTimeInterval(-WatchLoopPolicy.recordsRetention)
            contents.pumpEvents = contents.pumpEvents.filter { !$0.value.acknowledged || $0.value.record.date > cutoff }
            contents.glucose.removeAll { contents.acknowledgedGlucose.contains($0.id) && $0.dateString <= cutoff }
            contents.carbs.removeAll { contents.acknowledgedCarbs.contains($0.id ?? "") && $0.createdAt <= cutoff }
            contents.tddHistory.removeAll { ($0.date ?? .distantPast) <= cutoff }
            let keptTDD = Set(contents.tddHistory.map(Self.tddKey))
            contents.acknowledgedTDD = contents.acknowledgedTDD?.intersection(keptTDD)
        }
    }

    /// The loan's boluses and carbs, each with when the watch's own upload of it to Nightscout finished.
    func remoteGuardRecords() -> (doses: [WatchLoanRemoteGuard.LoanRecord], carbs: [WatchLoanRemoteGuard.LoanRecord]) {
        let contents = snapshot
        var known: [String: Date] = [:]
        for (id, batch) in contents.sentBatches ?? [:] {
            guard let batchID = UUID(uuidString: id),
                  let uploaded = WatchLoanNightscoutUploader.treatmentsUploadedAt(batchID) else { continue }
            for key in batch.keys {
                known[key] = min(known[key] ?? uploaded, uploaded)
            }
        }
        let doses = contents.pumpEvents.compactMap { key, stored -> WatchLoanRemoteGuard.LoanRecord? in
            let dose = stored.record.dose
            guard dose.type == .bolus else { return nil }
            // a running or unconfirmed bolus counts with what it was programmed to give
            let units = dose.isMutable || stored.bookedIntent
                ? dose.programmedUnits : (dose.deliveredUnits ?? dose.programmedUnits)
            return WatchLoanRemoteGuard.LoanRecord(date: dose.startDate, amount: Decimal(units), uploadedByWatchAt: known[key])
        }
        let carbs = contents.carbs.map { entry in
            WatchLoanRemoteGuard.LoanRecord(
                date: entry.actualDate ?? entry.createdAt,
                amount: entry.carbs,
                uploadedByWatchAt: known[Self.carbsKey(entry)]
            )
        }
        return (doses, carbs)
    }
}

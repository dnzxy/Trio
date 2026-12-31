import Foundation
import LoopKit
import Testing

@testable import Trio

/// Trio on Watch's own Nightscout uploads (`WatchLoanNightscout`): the keys Nightscout matches a treatment on
/// (`created_at`, `eventType`, `id`) must be the ones the phone uploads after the loan, or every dose shows twice.
@Suite("Trio on Watch: Nightscout uploads") struct WatchLoanNightscoutTests {
    static let now = Date(timeIntervalSince1970: 1_798_000_000)
    /// `NewPumpEvent` makes the dose's sync identifier the hex of its raw data, and the phone stores that.
    static let rawID = "726177"

    static func record(_ dose: DoseEntry, at date: Date = now) -> WatchLoanRecordBatch.PumpEventRecord {
        WatchLoanRecordBatch.PumpEventRecord(date: date, raw: Data("raw".utf8), title: "dose", dose: dose)
    }

    static func bolus(automatic: Bool?, manual: Bool = false, sync: String = "ab12") -> DoseEntry {
        DoseEntry(
            type: .bolus, startDate: now, endDate: now.addingTimeInterval(40), value: 1.2, unit: .units,
            decisionId: nil, deliveredUnits: 1.2, syncIdentifier: sync, automatic: automatic, manuallyEntered: manual
        )
    }

    @Test("A bolus is SMB, Bolus or External Insulin as on the phone, under its sync identifier") func boluses() throws {
        let smb = try #require(WatchLoanNightscout.treatment(for: Self.record(Self.bolus(automatic: true))))
        #expect(smb.eventType == "SMB")
        #expect(smb.id == Self.rawID)
        #expect(smb.createdAt == Self.now)
        #expect(smb.insulin == 1.2)
        #expect(WatchLoanNightscout.treatment(for: Self.record(Self.bolus(automatic: nil)))?.eventType == "SMB")
        #expect(WatchLoanNightscout.treatment(for: Self.record(Self.bolus(automatic: false)))?.eventType == "Bolus")
        #expect(
            WatchLoanNightscout.treatment(for: Self.record(Self.bolus(automatic: false, manual: true)))?
                .eventType == "External Insulin"
        )
    }

    @Test("A temp basal carries rate and minutes; scheduled basal isn't uploaded") func basal() throws {
        let temp = DoseEntry(
            type: .tempBasal, startDate: Self.now, endDate: Self.now.addingTimeInterval(30 * 60), value: 1.5,
            unit: .unitsPerHour, decisionId: nil, syncIdentifier: "cd34"
        )
        let treatment = try #require(WatchLoanNightscout.treatment(for: Self.record(temp)))
        #expect(treatment.eventType == "Temp Basal")
        #expect(treatment.duration == 30)
        #expect(treatment.rate == 1.5)
        #expect(treatment.absolute == 1.5)
        #expect(treatment.id == Self.rawID)
        let scheduled = DoseEntry(
            type: .basal, startDate: Self.now, endDate: Self.now.addingTimeInterval(1800), value: 1, unit: .unitsPerHour,
            decisionId: nil
        )
        #expect(WatchLoanNightscout.treatment(for: Self.record(scheduled)) == nil)
    }

    @Test("Suspend and resume are notes, as the phone uploads them") func suspendResume() {
        let suspend = DoseEntry(type: .suspend, startDate: Self.now, endDate: Self.now, value: 0, unit: .units, decisionId: nil)
        #expect(WatchLoanNightscout.treatment(for: Self.record(suspend))?.notes == "PumpSuspend")
        #expect(WatchLoanNightscout.treatment(for: Self.record(suspend))?.eventType == "Note")
    }

    @Test("Carbs keep their entry id and date; fat/protein equivalents aren't uploaded from the watch") func carbs() throws {
        let entry = CarbsEntry(
            id: "E1", createdAt: Self.now, actualDate: Self.now.addingTimeInterval(-600), carbs: 25, fat: nil, protein: nil,
            note: "x", enteredBy: "Trio", isFPU: false, fpuID: nil
        )
        let treatment = try #require(WatchLoanNightscout.treatment(for: entry))
        #expect(treatment.eventType == "Carb Correction")
        #expect(treatment.id == "E1")
        #expect(treatment.createdAt == Self.now.addingTimeInterval(-600))
        #expect(treatment.carbs == 25)
        let fpu = CarbsEntry(
            id: "E2", createdAt: Self.now, actualDate: nil, carbs: 10, fat: nil, protein: nil, note: nil, enteredBy: "Trio",
            isFPU: true, fpuID: "F"
        )
        #expect(WatchLoanNightscout.treatment(for: fpu) == nil)
    }

    @Test("Encoded with the phone's keys: created_at, eventType, id") func keys() throws {
        let treatment = try #require(WatchLoanNightscout.treatment(for: Self.record(Self.bolus(automatic: true))))
        let json = try #require(
            JSONSerialization.jsonObject(with: JSONCoding.encoder.encode([treatment])) as? [[String: Any]]
        ).first
        #expect(json?["eventType"] as? String == "SMB")
        #expect(json?["id"] as? String == Self.rawID)
        #expect(json?["enteredBy"] as? String == "Trio")
        #expect(json?["created_at"] != nil)
        #expect(json?["createdAt"] == nil)
    }

    @Test("SMB is checked before external, as the phone's determineBolusEventType") func order() {
        #expect(WatchLoanNightscout.treatment(for: Self.record(Self.bolus(automatic: nil, manual: true)))?.eventType == "SMB")
    }

    @Test("Only doses the phone stores are uploaded: not mutable, with raw data") func storable() {
        let running = DoseEntry(
            type: .tempBasal, startDate: Self.now, endDate: Self.now.addingTimeInterval(1800), value: 2, unit: .unitsPerHour,
            decisionId: nil, isMutable: true
        )
        let batch = WatchLoanRecordBatch(
            version: WatchLoanRecordBatch.currentVersion, batchID: UUID(), epoch: 1, sentAt: Self.now,
            pumpEvents: [Self.record(Self.bolus(automatic: true)), Self.record(running)],
            runningTemp: nil, carbs: [], deletedCarbIDs: [], glucose: []
        )
        #expect(WatchLoanNightscout.treatments(from: batch).map(\.eventType) == ["SMB"])
    }

    @Test("Device status: suggested at its deliverAt, enacted at the loop, as the phone uploads them") func deviceStatusTimes() {
        var determination = Determination(from: "{\"reason\": \"\"}")!
        determination.deliverAt = Self.now.addingTimeInterval(-20)
        determination.current_target = 108
        let status = WatchLoanNightscout.deviceStatus(
            determination: determination, enacted: true, units: .mmolL, at: Self.now, iob: 1.5, reservoir: 40,
            suspended: false, bolusing: false, dosingMode: "automatic", version: "1", watchBattery: 80
        )
        #expect(status.openaps.suggested.timestamp == Self.now.addingTimeInterval(-20))
        #expect(status.openaps.enacted?.timestamp == Self.now)
        #expect(status.openaps.suggested.current_target == 6)
        #expect(status.createdAt == Self.now)
    }
}

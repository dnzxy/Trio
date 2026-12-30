import Foundation
import LoopKit
import Testing
@testable import Trio

@Suite("Watch dosing history") struct TrioOnWatchHistoryTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    private func stored(_ dose: DoseEntry, booked: Bool = false) -> WatchLoanStoredPumpEvent {
        WatchLoanStoredPumpEvent(
            record: .init(date: dose.startDate, raw: Data(), title: "", dose: dose),
            storedAt: dose.startDate,
            bookedIntent: booked,
            acknowledged: false
        )
    }

    private func bolus(_ units: Double, at date: Date, automatic: Bool, mutable: Bool = false, id: String) -> DoseEntry {
        DoseEntry(
            type: .bolus,
            startDate: date,
            endDate: date.addingTimeInterval(60),
            value: units,
            unit: .units,
            doseId: nil,
            deliveredUnits: mutable ? nil : units,
            syncIdentifier: id,
            automatic: automatic,
            isMutable: mutable
        )
    }

    private func carbs(_ grams: Decimal, at date: Date, id: String, fpu: Bool = false) -> CarbsEntry {
        CarbsEntry(
            id: id,
            createdAt: date,
            actualDate: date,
            carbs: grams,
            fat: nil,
            protein: nil,
            note: nil,
            enteredBy: "Trio",
            isFPU: fpu,
            fpuID: nil
        )
    }

    @Test("The iPhone's entries from the grant and the watch's own, newest first, last 6 hours only") func entries() {
        let phone = [
            PumpHistoryEvent(id: "p-old", type: .bolus, timestamp: ago(7 * 60), amount: 5),
            PumpHistoryEvent(id: "p-bolus", type: .bolus, timestamp: ago(60), amount: 2, isSMB: false),
            PumpHistoryEvent(id: "p-smb", type: .smb, timestamp: ago(50), amount: 0.4, isSMB: true),
            PumpHistoryEvent(id: "p-cancel", type: .tempBasal, timestamp: ago(45), rate: 0, temp: .absolute),
            PumpHistoryEvent(id: "p-cancel-d", type: .tempBasalDuration, timestamp: ago(45), durationMin: 0),
            PumpHistoryEvent(id: "p-temp", type: .tempBasal, timestamp: ago(40), rate: 1.1, temp: .absolute),
            PumpHistoryEvent(id: "p-temp-d", type: .tempBasalDuration, timestamp: ago(40), durationMin: 30),
            PumpHistoryEvent(id: "p-suspend", type: .pumpSuspend, timestamp: ago(35)),
            PumpHistoryEvent(id: "p-resume", type: .pumpResume, timestamp: ago(34))
        ]
        let watch = [
            stored(bolus(3.5, at: ago(9), automatic: false, id: "w-bolus")),
            stored(bolus(0.3, at: ago(20), automatic: true, id: "w-smb")),
            stored(DoseEntry(
                type: .basal,
                startDate: ago(30),
                endDate: ago(25),
                value: 0.9,
                unit: .unitsPerHour,
                doseId: nil
            ))
        ]
        let entries = TrioOnWatchHistoryEntry.entries(
            phoneHistory: phone,
            phoneCarbs: [carbs(20, at: ago(61), id: "p-carbs"), carbs(15, at: ago(61), id: "p-fpu", fpu: true)],
            watchEvents: watch,
            watchCarbs: [carbs(45, at: ago(10), id: "w-carbs")],
            now: now
        )

        #expect(entries.map(\.id) == [
            "w-bolus", "w-carbs", "w-smb", "p-resume", "p-suspend", "p-temp", "p-smb", "p-bolus", "p-carbs"
        ])
        #expect(entries.map(\.kind) == [.bolus, .carbs, .smb, .resume, .suspend, .tempBasal, .smb, .bolus, .carbs])
        #expect(entries.filter(\.fromPhone).map(\.id) == ["p-resume", "p-suspend", "p-temp", "p-smb", "p-bolus", "p-carbs"])
        let temp = entries.first { $0.id == "p-temp" }
        #expect(temp?.amount == 1.1)
        #expect(temp?.endsAt == ago(10))
        #expect(entries.first?.amount == 3.5)
    }

    @Test("A booked dose the pump never confirmed shows as not confirmed and counts its programmed units") func unconfirmed() {
        let booked = stored(bolus(1, at: ago(5), automatic: false, mutable: true, id: "booked"), booked: true)
        let running = stored(DoseEntry(
            type: .bolus,
            startDate: ago(1),
            endDate: now.addingTimeInterval(60),
            value: 2,
            unit: .units,
            doseId: nil,
            deliveredUnits: 0.5,
            syncIdentifier: "running",
            automatic: false,
            isMutable: true
        ))
        let delivered = stored(bolus(0.3, at: ago(30), automatic: true, id: "smb"))
        let entries = TrioOnWatchHistoryEntry.entries(
            phoneHistory: [],
            phoneCarbs: [],
            watchEvents: [booked, running, delivered],
            watchCarbs: [],
            now: now
        )

        #expect(entries.map(\.delivery) == [.delivering, .unconfirmed, .delivered])
        #expect(entries.prefix(2).map(\.amount) == [2, 1])
        #expect(abs(Double(truncating: (entries[2].amount ?? 0) as NSNumber) - 0.3) < 0.001)
        #expect(entries[1].timeLine == "not confirmed")
    }

    @Test("Insulin shows doses, temps and suspends; meals show carbs with their fat and protein") func filters() {
        let meal = CarbsEntry(
            id: "meal",
            createdAt: ago(15),
            actualDate: ago(15),
            carbs: 40,
            fat: 12,
            protein: 20,
            note: nil,
            enteredBy: "Trio",
            isFPU: false,
            fpuID: nil
        )
        let entries = TrioOnWatchHistoryEntry.entries(
            phoneHistory: [PumpHistoryEvent(id: "p-suspend", type: .pumpSuspend, timestamp: ago(35))],
            phoneCarbs: [meal],
            watchEvents: [stored(bolus(2, at: ago(10), automatic: false, id: "w-bolus"))],
            watchCarbs: [],
            now: now
        )

        typealias Filter = TrioOnWatchHistoryView.Filter
        #expect(entries.filter(Filter.all.includes).map(\.id) == ["w-bolus", "meal", "p-suspend"])
        #expect(entries.filter(Filter.insulin.includes).map(\.id) == ["w-bolus", "p-suspend"])
        #expect(entries.filter(Filter.meals.includes).map(\.id) == ["meal"])
        #expect(entries[1].fat == 12)
        #expect(entries[1].protein == 20)
    }
}

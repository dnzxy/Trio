import Foundation
import LoopKit

/// What Trio on Watch uploads to Nightscout itself while it holds the pump, built the way this phone builds its own
/// uploads, so the phone's upload after the loan lands on the same entries instead of adding copies.
///
/// Nightscout keeps one treatment per `created_at` + `eventType` + Trio `id` (its treatment fallback key). The phone
/// stores the watch's doses under their sync identifier (`storePumpEvents(idFromSyncIdentifier:)`) and its carbs
/// under their entry id, so both uploads carry the same three. Readings are matched by Nightscout on their date.
///
/// Compiled into the watch app and the phone (its tests).
enum WatchLoanNightscout {
    /// A treatment in the keys of the phone's `NightscoutTreatment`; dates in the phone's `customISO8601`.
    struct Treatment: Encodable, Equatable {
        var eventType: String
        var createdAt: Date
        var enteredBy = "Trio"
        var insulin: Decimal?
        var duration: Int?
        var rate: Decimal?
        var absolute: Decimal?
        var carbs: Decimal?
        var notes: String?
        var id: String?
        var fpuID: String?

        enum CodingKeys: String, CodingKey {
            case eventType
            case createdAt = "created_at"
            case enteredBy
            case insulin
            case duration
            case rate
            case absolute
            case carbs
            case notes
            case id
            case fpuID
        }
    }

    /// The batch's finalized doses and carbs, as the phone's `getPumpHistoryNotYetUploadedToNightscout` and
    /// `getCarbsNotYetUploadedToNightscout` would upload them once stored. Scheduled basal isn't uploaded (as on the
    /// phone); a running temp basal goes once it is finalized.
    static func treatments(from batch: WatchLoanRecordBatch) -> [Treatment] {
        // only what the phone stores (`storablePumpEvents`), or its upload would never replace it
        batch.pumpEvents.filter { !$0.dose.isMutable && !$0.raw.isEmpty }.compactMap(treatment(for:))
            + batch.carbs.compactMap(treatment(for:))
    }

    static func treatment(for record: WatchLoanRecordBatch.PumpEventRecord) -> Treatment? {
        let dose = record.dose
        // what the phone stores as the row's sync identifier, and so as its id (`storePumpEvents`)
        let id = record.newPumpEvent.dose?.syncIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        switch dose.type {
        case .bolus:
            // as `determineBolusEventType`, in its order: SMB (the kit's `automatic`, unset counts as automatic), then
            // external, else bolus
            let eventType = (dose.automatic ?? true) ? "SMB" : dose.manuallyEntered ? "External Insulin" : "Bolus"
            return Treatment(
                eventType: eventType,
                createdAt: record.date,
                insulin: rounded(dose.deliveredUnits ?? dose.programmedUnits),
                id: id
            )
        case .tempBasal:
            let minutes = Int((dose.endDate.timeIntervalSince(dose.startDate) / 60).rounded())
            let rate = rounded(dose.unitsPerHour)
            return Treatment(eventType: "Temp Basal", createdAt: record.date, duration: minutes, rate: rate, absolute: rate, id: id)
        case .suspend:
            return Treatment(eventType: "Note", createdAt: record.date, notes: "PumpSuspend")
        case .resume:
            return Treatment(eventType: "Note", createdAt: record.date, notes: "PumpResume")
        case .basal:
            return nil
        }
    }

    /// Doubles from the kit to three decimals, without a binary tail (1.2, not 1.19999…).
    static func rounded(_ value: Double) -> Decimal {
        Decimal(string: String(format: "%.3f", value)).map { NSDecimalNumber(decimal: $0).decimalValue } ?? Decimal(value)
    }

    static func treatment(for entry: CarbsEntry) -> Treatment? {
        guard entry.carbs > 0, entry.isFPU != true else { return nil }
        return Treatment(
            eventType: "Carb Correction",
            createdAt: entry.actualDate ?? entry.createdAt,
            carbs: entry.carbs,
            notes: entry.note,
            id: entry.id,
            fpuID: entry.fpuID
        )
    }

    /// One loop of the watch as a Nightscout device status, in the keys the phone's `NightscoutStatus` uses and
    /// LoopFollow and Nightscout read: the determination as `suggested`, and as `enacted` when the watch's commands
    /// were confirmed; IOB; the pump's reservoir and state; the watch's battery as the uploader's.
    struct DeviceStatus: Encodable {
        struct OpenAPS: Encodable {
            struct IOB: Encodable {
                var iob: Decimal
                var timestamp: Date
            }

            var iob: IOB?
            var suggested: Determination
            var enacted: Determination?
            var version: String
            var dosingMode: String
        }

        struct Pump: Encodable {
            struct Status: Encodable {
                var status: String
                var bolusing: Bool
                var suspended: Bool
                var timestamp: Date
            }

            var clock: Date
            var reservoir: Decimal?
            var status: Status
        }

        struct Uploader: Encodable {
            var battery: Int?
            var name = "Apple Watch"
        }

        var device: String
        var openaps: OpenAPS
        var pump: Pump
        var uploader: Uploader
        /// When the watch's loop ran.
        var createdAt: Date

        enum CodingKeys: String, CodingKey {
            case device
            case openaps
            case pump
            case uploader
            case createdAt = "created_at"
        }
    }

    static let deviceName = "Trio on Apple Watch"

    /// As the phone's `performUploadDeviceStatus`: the suggestion's timestamp is its `deliverAt`, the enacted one's
    /// the loop's time; for mmol/L users the target and guard values in mmol/L. (The phone also converts the values in
    /// the reason text and adds TDD to it; the watch's reason stays as oref wrote it.)
    static func deviceStatus(
        determination: Determination,
        enacted: Bool,
        units: GlucoseUnits,
        at: Date,
        iob: Decimal?,
        reservoir: Double?,
        suspended: Bool,
        bolusing: Bool,
        dosingMode: String,
        version: String,
        watchBattery: Int?
    ) -> DeviceStatus {
        var shown = determination
        if units == .mmolL {
            shown.current_target = shown.current_target?.asMmolL
            shown.minGuardBG = shown.minGuardBG?.asMmolL
            shown.minPredBG = shown.minPredBG?.asMmolL
            shown.threshold = shown.threshold?.asMmolL
        }
        var suggested = shown
        suggested.timestamp = shown.deliverAt ?? at
        var enactedDetermination = shown
        enactedDetermination.timestamp = at
        return DeviceStatus(
            device: deviceName,
            openaps: DeviceStatus.OpenAPS(
                iob: iob.map { DeviceStatus.OpenAPS.IOB(iob: $0, timestamp: at) },
                suggested: suggested,
                enacted: enacted ? enactedDetermination : nil,
                version: version,
                dosingMode: dosingMode
            ),
            pump: DeviceStatus.Pump(
                clock: at,
                reservoir: reservoir.map { Decimal($0) },
                status: DeviceStatus.Pump.Status(
                    status: suspended ? "suspended" : bolusing ? "bolusing" : "normal",
                    bolusing: bolusing,
                    suspended: suspended,
                    timestamp: at
                )
            ),
            uploader: DeviceStatus.Uploader(battery: watchBattery),
            createdAt: at
        )
    }
}

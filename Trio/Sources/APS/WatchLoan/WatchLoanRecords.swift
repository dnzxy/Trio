import Foundation
import LoopKit

/// An override or temp target the watch started or stopped. The phone applies each one once, by `id`.
struct WatchLoanAdjustmentChange: Codable, Equatable {
    enum Kind: String, Codable {
        case override
        case tempTarget
    }

    var id: UUID
    var kind: Kind
    /// The preset started; nil stops the running one.
    var presetID: String?
    var presetName: String?
    var at: Date
}

/// A manual bolus the watch is giving, so the phone can show it and cancel it. Shown on the phone, never stored.
struct WatchLoanBolusProgress: Codable, Equatable {
    var units: Decimal
    var delivered: Decimal
    /// When the pump took it; the phone's cancel names the bolus by this.
    var startedAt: Date
    /// The pump's own estimate, in seconds; nil from older watch builds.
    var duration: TimeInterval? = nil

    var fraction: Decimal { units > 0 ? min(1, delivered / units) : 0 }

    /// By the clock, so the phone's bar moves while the watch app sleeps; the pump gives it at a steady rate.
    func fraction(at now: Date) -> Decimal {
        guard let duration, duration > 0 else { return fraction }
        return min(1, max(0, Decimal(now.timeIntervalSince(startedAt) / duration)))
    }

    /// It should be over by now, but the pump hasn't said so yet.
    func isAwaitingPump(at now: Date) -> Bool {
        duration.map { now.timeIntervalSince(startedAt) >= $0 } ?? false
    }

    /// The phone stops showing it then, in case the watch's report that it ended never arrived. The watch asks
    /// the pump `WatchLoopPolicy.bolusEndMargin` after the estimated end, and its answer needs time to get here.
    var shownUntil: Date {
        startedAt.addingTimeInterval(duration.map { $0 + 90 } ?? 120 + 60 * NSDecimalNumber(decimal: units).doubleValue)
    }

    /// The batch clock drops sub-seconds.
    func isSame(startedAt other: Date) -> Bool { abs(startedAt.timeIntervalSince(other)) < 1 }
}

/// Records the watch sends while it holds the pump, and after. Merged by sync identifier.
/// What the watch's latest cycle computed and read from the pump. Shown on the phone, never stored.
struct WatchLoanLoopStatus: Codable, Equatable {
    /// The cycle the values are from.
    var at: Date
    var iob: Decimal?
    var cob: Decimal?
    /// mg/dL.
    var eventualGlucose: Int?
    var tempBasalRate: Decimal?
    var tempBasalEndsAt: Date?
    var insulinSuspended = false
    var reservoir: Double?
    /// An Omnipod reports its reservoir only below 50 U.
    var reservoirAboveReadingLimit = false
    var podEndsAt: Date?
    /// The last determination's predictions in mg/dL, by "iob", "zt", "cob" and "uam"; nil from older watch builds.
    var forecastLines: [String: [Int]]? = nil
}

struct WatchLoanRecordBatch: Codable {
    static let currentVersion = 1

    /// A pump event as the kit reported it. The sync identifier is the hex of `raw`, as `NewPumpEvent` makes it.
    struct PumpEventRecord: Codable, Equatable {
        var date: Date
        var raw: Data
        var title: String
        var dose: DoseEntry
        /// The sync identifier of a dose the watch had booked for an unconfirmed command, which this kit record replaces.
        /// The phone deletes its copy of that booking.
        var replacesSyncIdentifier: String? = nil

        var newPumpEvent: NewPumpEvent { NewPumpEvent(date: date, dose: dose, raw: raw, title: title) }
    }

    var version: Int
    var batchID: UUID
    var epoch: Int64
    var sentAt: Date
    /// Finalized doses only.
    var pumpEvents: [PumpEventRecord]
    /// The temp basal running when the batch was sent. Shown, never stored: the watch sends it finalized once it ends.
    var runningTemp: DoseEntry?
    var carbs: [CarbsEntry]
    var deletedCarbIDs: [String]
    var glucose: [BloodGlucose]
    /// The watch's last confirmed loop. Nil from a watch build that doesn't send it.
    var lastLoopAt: Date?
    /// The watch's latest override and temp target change, sent in every batch until the loan ends.
    var adjustmentChanges: [WatchLoanAdjustmentChange]? = nil
    /// The TDD rows the watch's loops stored, so the phone's TDD history has no hole for the loan. Nil from a watch
    /// build that doesn't send them.
    var tddRows: [OrefInputs.TDDRow]? = nil
    /// The watch's latest loop and pump readings, for the phone's Home. Nil from a watch build that doesn't send them.
    var loopStatus: WatchLoanLoopStatus? = nil
    /// The watch's UKF learned state, so the phone continues from it after the loan. Nil when the watch didn't smooth.
    var smootherState: UnscentedKalmanFilter.PersistedState? = nil
    /// The manual bolus running when the batch was sent; nil when none is.
    var bolus: WatchLoanBolusProgress? = nil

    /// Mutable doses would be purged by the phone driver's next pending report, and a dose without
    /// a sync identifier can't be merged twice safely.
    var storablePumpEvents: [NewPumpEvent] {
        pumpEvents.filter { !$0.dose.isMutable && !$0.raw.isEmpty }.map(\.newPumpEvent)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .customISO8601
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> WatchLoanRecordBatch {
        try JSONCoding.decoder.decode(WatchLoanRecordBatch.self, from: data)
    }
}

/// The phone's latest readings while the watch holds the pump. The phone's G7 connection stays up as a second display,
/// so it often has a reading the watch missed.
struct WatchLoanPhoneReadings: Codable, Equatable {
    var epoch: Int64
    var readings: [BloodGlucose]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .customISO8601
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> WatchLoanPhoneReadings {
        try JSONCoding.decoder.decode(WatchLoanPhoneReadings.self, from: data)
    }
}

/// The phone's answer once a batch is persisted.
struct WatchLoanRecordAck: Codable, Equatable {
    var epoch: Int64
    var batchID: UUID
}

/// Message keys in a WatchConnectivity payload.
enum WatchLoanWireKey {
    /// `WatchLoanWire` data: an envelope or the stop format.
    static let message = "watchLoan"
    /// Compressed `WatchLoanSnapshot`, only next to a grant.
    static let snapshot = "watchLoanSnapshot"
    /// A snapshot too large for one message goes in pieces; the last one comes with the grant.
    static let snapshotPartHeader = "watchLoanSnapshotPartHeader"
    static let snapshotPart = "watchLoanSnapshotPart"
    static let records = "watchLoanRecords"
    static let recordsAck = "watchLoanRecordsAck"
    /// `WatchLoanPhoneReadings`: the phone's own sensor readings, for the ones the watch misses.
    static let phoneReadings = "watchLoanPhoneReadings"
    /// `WatchLoanRemoteCommandSeen`: a remote command the phone handled or refused during the loan, so the watch drops
    /// the copy the sender sent straight to it.
    static let remoteCommandSeen = "watchLoanRemoteCommandSeen"

    static let all = [message, snapshot, snapshotPartHeader, snapshotPart, records, recordsAck, phoneReadings, remoteCommandSeen]

    /// Loan payloads go to the loan coordinator; every other watch message keeps its existing path.
    static func isLoanPayload(_ payload: [String: Any]) -> Bool {
        all.contains { payload[$0] != nil }
    }

    /// In the phone's reply to the watch's status query: the phone's loan epoch.
    static let phoneEpoch = "watchLoanPhoneEpoch"

    /// The phone's drag-to-watch Start: asks the watch to start as if Start was tapped on it. Live only, with a reply.
    static let startAsk = "watchLoanStartAsk"
    /// In the watch's reply: `startRequested`, or the `LoanRefusal` raw value that kept it from asking.
    static let startAnswer = "watchLoanStartAnswer"
    static let startRequested = "requested"

    static func isStatusQuery(_ payload: [String: Any]) -> Bool {
        guard let data = payload[message] as? Data, case let .message(envelope) = WatchLoanWire.decode(data) else { return false }
        return envelope.message.kind == .statusQuery
    }
}

/// Which incoming messages the phone passes on. Persisted, so a relaunch keeps dropping what it saw.
struct WatchLoanInbox: Codable, Equatable {
    static let capacity = 512

    private(set) var seen: [UUID] = []

    /// False for a message already passed on. Marks it seen.
    mutating func accept(_ id: UUID) -> Bool {
        guard !seen.contains(id) else { return false }
        seen.append(id)
        if seen.count > Self.capacity { seen.removeFirst(seen.count - Self.capacity) }
        return true
    }

    /// Below the phone's epoch, only the kinds whose rows answer an older loan get through: a new request,
    /// a hand-back (acked again), and the stop and records, which carry what happened in that loan.
    static func passes(_ message: WatchLoanMessage, phoneEpoch: Int64?) -> Bool {
        guard let phoneEpoch, message.epoch < phoneEpoch else { return true }
        switch message.kind {
        case .handBack,
             .records,
             .request,
             .treatmentReceived,
             .treatmentResult:
            return true
        case .grantRejected:
            // a watch that never got the grant doesn't know its epoch; the phone acts only on its own request ID
            return true
        case .grant,
             .handBackAck,
             .holding,
             .refused,
             .status,
             .statusQuery,
             .treatmentRequest:
            return false
        }
    }
}

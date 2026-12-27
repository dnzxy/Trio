import CryptoKit
import Foundation

/// A remote command (LoopFollow) that comes to the watch two ways while it holds the pump: straight from the sender as
/// a push, and passed on by the phone (`TrioRemoteControl.relayToWatch`). Both copies carry the same key, so the watch
/// acts on one of them (`WatchLoanRemoteLedger`).
///
/// The sender seals the command with remote control's shared secret, which the watch gets with the loan's snapshot
/// (`WatchLoanSnapshot.remoteControl`); only what the watch acts on is read here.
struct WatchLoanRemoteCommand: Decodable, Equatable {
    let commandType: String
    let timestamp: TimeInterval
    let bolusAmount: Decimal?
    let target: Int?
    let duration: Int?
    let carbs: Int?
    let protein: Int?
    let fat: Int?
    let overrideName: String?
    let scheduledTime: TimeInterval?
    let commandId: String?
    let mealId: String?
    let returnNotification: ReturnInfo?

    /// Where the answer goes (`CommandPayload.ReturnNotificationInfo`).
    struct ReturnInfo: Decodable, Equatable {
        let productionEnvironment: Bool
        let deviceToken: String
        let bundleId: String
        let teamId: String
        let keyId: String
        let apnsKey: String

        enum CodingKeys: String, CodingKey {
            case productionEnvironment = "production_environment"
            case deviceToken = "device_token"
            case bundleId = "bundle_id"
            case teamId = "team_id"
            case keyId = "key_id"
            case apnsKey = "apns_key"
        }
    }

    enum CodingKeys: String, CodingKey {
        case timestamp
        case target
        case duration
        case carbs
        case protein
        case fat
        case overrideName
        case commandType = "command_type"
        case bolusAmount = "bolus_amount"
        case scheduledTime = "scheduled_time"
        case commandId = "command_id"
        case mealId = "meal_id"
        case returnNotification = "return_notification"
    }

    /// As the phone's remote control (`TrioRemoteControl.timeWindow` and `futureTolerance`).
    static let timeWindow: TimeInterval = 720
    static let futureTolerance: TimeInterval = 120

    /// The commands the watch runs while it holds the pump (`TrioRemoteControl.CommandType.goesToWatchDuringLoan`).
    static let runOnWatch: Set<String> = [
        "bolus", "meal", "start_override", "cancel_override", "temp_target", "cancel_temp_target"
    ]

    enum OpenError: Error, Equatable {
        case unreadable
        /// Sealed with another secret than the watch has.
        case wrongSecret
        case undecodable
    }

    /// As the phone's `SecureMessenger`: AES-GCM with the secret's SHA-256, nonce first and tag last.
    static func open(_ encrypted: String, secret: String) throws(OpenError) -> WatchLoanRemoteCommand {
        guard let combined = Data(base64Encoded: encrypted), let box = try? AES.GCM.SealedBox(combined: combined) else {
            throw .unreadable
        }
        let key = SymmetricKey(data: SHA256.hash(data: Data(secret.utf8)))
        guard let json = try? AES.GCM.open(box, using: key) else { throw .wrongSecret }
        guard let command = try? JSONDecoder().decode(WatchLoanRemoteCommand.self, from: json) else { throw .undecodable }
        return command
    }

    var key: String {
        Self.key(
            commandId: commandId,
            commandType: commandType,
            timestamp: timestamp,
            bolusAmount: bolusAmount,
            carbs: carbs,
            fat: fat,
            protein: protein,
            target: target,
            duration: duration,
            overrideName: overrideName,
            scheduledTime: scheduledTime,
            mealId: mealId
        )
    }

    /// The phone's key for its repeat guard (`HandledRemoteCommands`), which it also gives the copy it passes on: the
    /// sender's command ID, or else the send time, type and every value the command carries.
    static func key(
        commandId: String?,
        commandType: String,
        timestamp: TimeInterval,
        bolusAmount: Decimal?,
        carbs: Int?,
        fat: Int?,
        protein: Int?,
        target: Int?,
        duration: Int?,
        overrideName: String?,
        scheduledTime: TimeInterval?,
        mealId: String?
    ) -> String {
        if let commandId { return "id:" + commandId }
        let values: [String] = [
            commandType,
            "\(timestamp)",
            bolusAmount.map { "\($0)" } ?? "-",
            carbs.map(String.init) ?? "-",
            fat.map(String.init) ?? "-",
            protein.map(String.init) ?? "-",
            target.map(String.init) ?? "-",
            duration.map(String.init) ?? "-",
            overrideName ?? "-",
            scheduledTime.map { "\($0)" } ?? "-",
            mealId ?? "-"
        ]
        return "content:" + values.joined(separator: "|")
    }

    /// The phone's wording (`TrioRemoteControl.timestampRejection`).
    func timestampRejection(now: Date) -> String? {
        let age = now.timeIntervalSince1970 - timestamp
        if age > Self.timeWindow { return "Command rejected: the message is too old (sent \(Int(age)) seconds ago)." }
        if age < -Self.futureTolerance { return "Command rejected: the message has an invalid future timestamp." }
        return nil
    }
}

/// Which remote commands the watch has had, and how it answered them. Persisted, so a relaunch keeps dropping the
/// second copy. The first copy claims the key; the second is dropped (straight from the sender) or answered with the
/// first one's outcome (passed on by the phone), which tells the phone whether the sender has that answer already.
struct WatchLoanRemoteLedger: Codable, Equatable {
    /// Longer than both copies can be apart: a command older than the time window isn't run.
    static let retention: TimeInterval = 24 * 60 * 60

    enum Via: String, Codable {
        case phone
        case direct
    }

    struct Entry: Codable, Equatable {
        var via: Via
        var claimedAt: Date
        var outcome: WatchLoanTreatmentOutcome?
        /// The watch's own answer reached Apple, so the sender has it.
        var senderAnswered = false
    }

    private(set) var entries: [String: Entry] = [:]

    func entry(_ key: String) -> Entry? { entries[key] }

    /// True when `key` is new: it is now claimed for `via`.
    mutating func claim(_ key: String, via: Via, at now: Date) -> Bool {
        entries = entries.filter { now.timeIntervalSince($0.value.claimedAt) < Self.retention }
        guard entries[key] == nil else { return false }
        entries[key] = Entry(via: via, claimedAt: now)
        return true
    }

    mutating func record(_ key: String, outcome: WatchLoanTreatmentOutcome, senderAnswered: Bool = false) {
        entries[key]?.outcome = outcome
        if senderAnswered { entries[key]?.senderAnswered = true }
    }
}

/// The phone's remote treatment guard (`RemoteTreatmentGuard`) for a command the watch got straight from the sender:
/// a bolus or carbs the sender can't have known of stops it. Known means in Nightscout when the command was sent: the
/// watch's own upload had finished, or the phone had taken the record a minute before (`phoneUploadLag`). Anything
/// dated after the command was sent is unknown too, as on the phone.
enum WatchLoanRemoteGuard {
    static let unknownInsulinThreshold = RemoteTreatmentGuardThresholds.unknownInsulinThreshold
    /// The phone uploads a record within about this long of taking it. Assumed, not reported back.
    static let phoneUploadLag: TimeInterval = 60
    static let lookback: TimeInterval = 6 * 60 * 60

    struct Record: Equatable {
        let date: Date
        /// Units for a dose (programmed while it runs), grams for carbs.
        let amount: Decimal
        /// When it was in Nightscout; nil while it isn't known to be.
        let inNightscoutAt: Date?
    }

    /// The loan's records the sender can't have known of when it sent the command: dated after it was sent, or not in
    /// Nightscout by then. `boundedByNow` for carbs: one dated ahead of now counts only by Nightscout.
    static func unknown(_ records: [Record], sentAt: Date, loanStart: Date, now: Date, boundedByNow: Bool) -> [Record] {
        let from = max(loanStart, now.addingTimeInterval(-lookback))
        return records.filter { record in
            guard record.amount > 0 else { return false }
            if record.date > sentAt {
                if !boundedByNow || record.date <= now { return true }
                // carbs dated ahead (a scheduled meal): only by Nightscout, as the phone's marker rule
                return record.inNightscoutAt.map { $0 > sentAt } ?? true
            }
            guard record.date >= from else { return false }
            return record.inNightscoutAt.map { $0 > sentAt } ?? true
        }
    }

    /// As the phone: unknown insulin of at least a fifth of the bolus stops it.
    static func bolusRejection(
        requested: Decimal,
        doses: [Record],
        sentAt: Date,
        loanStart: Date,
        now: Date
    ) -> String? {
        let unknown = unknown(doses, sentAt: sentAt, loanStart: loanStart, now: now, boundedByNow: false)
        let units = unknown.reduce(Decimal(0)) { $0 + $1.amount }
        guard units > 0, units >= requested * unknownInsulinThreshold else { return nil }
        return "Command rejected: \(format(units, scale: 2)) U of insulin was given on Apple Watch that you had not seen when you sent this. Check, and send it again if it's still needed."
    }

    /// As the phone: any carb entry the sender didn't know of stops it.
    static func carbsRejection(carbs: [Record], sentAt: Date, loanStart: Date, now: Date) -> String? {
        let unknown = unknown(carbs, sentAt: sentAt, loanStart: loanStart, now: now, boundedByNow: true)
        guard !unknown.isEmpty else { return nil }
        let grams = format(unknown.reduce(Decimal(0)) { $0 + $1.amount }, scale: 0)
        return unknown.count == 1
            ? "Command rejected: a carb entry of \(grams) g was recorded on Apple Watch that you had not seen."
            : "Command rejected: \(unknown.count) carb entries totaling \(grams) g were recorded on Apple Watch that you had not seen."
    }

    static func format(_ value: Decimal, scale: Int) -> String {
        var input = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &input, scale, .plain)
        return NSDecimalNumber(decimal: rounded).description(withLocale: Locale(identifier: "en_US_POSIX"))
    }
}

/// The phone's thresholds, in a file the watch builds too.
enum RemoteTreatmentGuardThresholds {
    static let unknownInsulinThreshold: Decimal = 0.2
}

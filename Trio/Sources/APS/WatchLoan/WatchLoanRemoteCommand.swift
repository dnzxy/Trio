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
    /// Newest Nightscout `_id` among the treatments the sender had fetched (`CommandPayload.knownThroughId`).
    let knownThroughId: String?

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
        case knownThroughId = "known_through_id"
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
        /// A copy straight from the sender that has an address for the answer: the watch answers it when done.
        var willAnswerSender = false
    }

    private(set) var entries: [String: Entry] = [:]

    func entry(_ key: String) -> Entry? { entries[key] }

    /// True when `key` is new: it is now claimed for `via`.
    mutating func claim(_ key: String, via: Via, at now: Date, willAnswerSender: Bool = false) -> Bool {
        entries = entries.filter { now.timeIntervalSince($0.value.claimedAt) < Self.retention }
        guard entries[key] == nil else { return false }
        entries[key] = Entry(via: via, claimedAt: now, willAnswerSender: willAnswerSender)
        return true
    }

    mutating func record(_ key: String, outcome: WatchLoanTreatmentOutcome, senderAnswered: Bool = false) {
        entries[key]?.outcome = outcome
        if senderAnswered { entries[key]?.senderAnswered = true }
    }
}

/// The phone's remote treatment guard (`RemoteTreatmentGuard`) for a command the watch got straight from the sender,
/// run on the watch with the same rules and wording: a bolus or carbs the sender can't have known of stop it.
///
/// Its candidates are the phone's own boluses and carbs of the last 6 hours, with their Nightscout `_id`s, taken at the
/// grant (`PhoneHistory`), and the loan's. The watch doesn't learn the `_id`s of the loan's records, so with the
/// sender's marker one counts as not uploaded (unknown), unless the watch's own upload of it had finished a minute
/// before the marker's server time. That is stricter than the phone, which knows the `_id`s of what it uploaded.
enum WatchLoanRemoteGuard {
    /// Allowed difference between the watch's clock and the Nightscout server's.
    static let markerSkew: TimeInterval = 60
    /// A phone record without an `_id` at the grant counts as uploaded once the marker is this much newer than the
    /// grant: the phone uploads what it stores right away. Assumed, not reported back.
    static let phoneUploadAllowance: TimeInterval = 5 * 60

    /// The phone's boluses and carbs at the grant, as its remote treatment guard reads them.
    struct PhoneHistory: Codable, Equatable {
        struct Item: Codable, Equatable {
            var date: Date
            /// Units, or grams.
            var amount: Decimal
            var nightscoutId: String?
            var createdAt: Date
        }

        var boluses: [Item]
        var carbs: [Item]
        /// When the phone started recording `_id`s for this site (`NightscoutObjectIdCache.firstRecordedAt`).
        var markerRuleStart: Date?
        var takenAt: Date
    }

    struct LoanRecord: Equatable {
        let date: Date
        /// Units (programmed while it runs), or grams.
        let amount: Decimal
        /// When the watch's own upload of it to Nightscout finished; nil when it hasn't (yet).
        let uploadedByWatchAt: Date?
    }

    static func candidates(
        phone: [PhoneHistory.Item],
        loan: [LoanRecord],
        takenAt: Date?,
        marker: NightscoutObjectId?
    ) -> [RemoteTreatmentGuard.Candidate] {
        let phoneCandidates = phone.map { item in
            // not uploaded yet at the grant: uploaded by now when the marker is well past the grant
            let assumedUploaded = item.nightscoutId == nil && marker.map { marker in
                takenAt.map { marker.date >= $0.addingTimeInterval(phoneUploadAllowance) } ?? false
            } == true
            return RemoteTreatmentGuard.Candidate(
                date: item.date,
                amount: item.amount,
                nightscoutId: assumedUploaded ? nil : item.nightscoutId,
                // created before the marker rule: judged by the send time only, as on the phone
                createdAt: assumedUploaded ? .distantPast : item.createdAt
            )
        }
        let loanCandidates = loan.map { record in
            // in Nightscout before the newest treatment the sender had seen: only the send-time rule
            let seen = marker.map { marker in
                record.uploadedByWatchAt.map { $0 <= marker.date.addingTimeInterval(-markerSkew) } ?? false
            } ?? false
            return RemoteTreatmentGuard.Candidate(
                date: record.date,
                amount: record.amount,
                nightscoutId: nil,
                createdAt: seen ? .distantPast : record.date
            )
        }
        return phoneCandidates + loanCandidates
    }

    static func context(
        _ command: WatchLoanRemoteCommand,
        history: PhoneHistory?,
        uploadsEnabled: Bool,
        now: Date
    ) -> RemoteTreatmentGuard.Context {
        RemoteTreatmentGuard.Context(
            sendTime: Date(timeIntervalSince1970: command.timestamp),
            now: now,
            knownThroughId: command.knownThroughId,
            isNightscoutUploadEnabled: uploadsEnabled,
            markerRuleStart: history?.markerRuleStart
        )
    }

    static func bolusRejection(
        requested: Decimal,
        command: WatchLoanRemoteCommand,
        history: PhoneHistory?,
        loanDoses: [LoanRecord],
        uploadsEnabled: Bool,
        now: Date
    ) -> String? {
        let context = context(command, history: history, uploadsEnabled: uploadsEnabled, now: now)
        let candidates = candidates(
            phone: history?.boluses ?? [],
            loan: loanDoses,
            takenAt: history?.takenAt,
            marker: context.knownThrough
        )
        return RemoteTreatmentGuard.evaluateBolus(requested: requested, boluses: candidates, context: context).rejectionMessage
    }

    static func carbsRejection(
        command: WatchLoanRemoteCommand,
        history: PhoneHistory?,
        loanCarbs: [LoanRecord],
        uploadsEnabled: Bool,
        now: Date
    ) -> String? {
        let context = context(command, history: history, uploadsEnabled: uploadsEnabled, now: now)
        let candidates = candidates(
            phone: history?.carbs ?? [],
            loan: loanCarbs,
            takenAt: history?.takenAt,
            marker: context.knownThrough
        )
        return RemoteTreatmentGuard.evaluateCarbs(carbEntries: candidates, context: context).rejectionMessage
    }
}

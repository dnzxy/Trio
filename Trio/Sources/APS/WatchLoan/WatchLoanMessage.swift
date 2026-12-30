import Foundation

enum LoanRefusal: String, Codable, Equatable, Hashable {
    // Start preconditions, checked by the host
    case featureOff
    case bolusRunning
    case unconfirmedCommand
    case deliveryUncertain
    case pumpStatusStale
    case versionMismatch
    case watchBatteryLow
    case notificationsOff
    case unsupportedWatch
    case phoneUnreachable
    case unsupportedDevice
    /// The CGM can be read on the watch, but its Read on Apple Watch setting is off.
    case cgmNotShared
    /// The watch has not paired with the sensor, so it would loop on the phone's readings only.
    case sensorNotPaired
    case pumpScreenOpen
    case indefiniteOverride
    case notClosedLoop
    // Hand-off
    case busy
    case releaseRefused
    case unknownRequest
    case staleEpoch
    case grantExpired
    // Grant validation, checked by the watch host
    case snapshotIncomplete
    case clockOffset
    case timeZoneMismatch
}

/// A loan message. `epoch` is the sender's loan epoch; for a grant it's the new loan's epoch.
struct WatchLoanMessage: Codable, Equatable, Hashable {
    enum Kind: Codable, Equatable, Hashable {
        // Watch to phone
        case request(requestID: UUID)
        case grantRejected(requestID: UUID, reason: LoanRefusal)
        case holding
        case records
        case handBack
        case status(WatchLoanState)
        /// The request arrived in time and is about to run; the result follows.
        case treatmentReceived(requestID: UUID)
        case treatmentResult(requestID: UUID, outcome: WatchLoanTreatmentOutcome)
        // Phone to watch
        case grant(requestID: UUID, expiresAt: Date)
        case refused(requestID: UUID, reason: LoanRefusal)
        case handBackAck
        case statusQuery
        case treatmentRequest(WatchLoanTreatmentRequest)
    }

    let epoch: Int64
    let kind: Kind
}

/// What the phone asks the watch to do while the watch holds the pump. The watch runs it through the same path and
/// checks as its own buttons; the phone never commands the pump itself.
enum WatchLoanTreatment: Codable, Equatable, Hashable {
    /// With `carbs`, a meal bolus: the watch books both, as its own Bolus button does.
    case bolus(units: Decimal, carbs: Decimal)
    case carbs(grams: Decimal, at: Date)
    /// Insulin given by pen or syringe: counted by the watch, never sent to the pump.
    case externalInsulin(units: Decimal, carbs: Decimal, at: Date)
    case startAdjustment(WatchLoanAdjustmentChange.Kind, presetID: String)
    case cancelOverride
    case cancelTempTarget
    case suspend
    case resume
    /// Stops the watch's running bolus only if it is the one that started at `startedAt`.
    case cancelBolus(startedAt: Date)

    /// Sent only while the watch is reachable, and never queued: insulin or its absence must not arrive late.
    var isLiveOnly: Bool {
        switch self {
        case .bolus,
             .cancelBolus,
             .resume,
             .suspend: return true
        case .cancelOverride,
             .cancelTempTarget,
             .carbs,
             .externalInsulin,
             .startAdjustment: return false
        }
    }

    /// Insulin of either kind: a new dose waits until the watch has counted the last one.
    var isInsulin: Bool {
        switch self {
        case .bolus,
             .externalInsulin: return true
        default: return false
        }
    }

    /// How long a request stays valid after the phone issued it; carbs and external insulin keep
    /// their entry time and never expire.
    var lifetime: TimeInterval? {
        switch self {
        // a late cancel still names its bolus, so it can't stop a newer one
        // external insulin is already in the body: counted late is better than never
        case .cancelBolus,
             .carbs,
             .externalInsulin: return nil
        case .cancelOverride,
             .cancelTempTarget,
             .startAdjustment: return WatchLoanTreatmentRequest.queuedLifetime
        case .bolus,
             .resume,
             .suspend: return WatchLoanTreatmentRequest.liveLifetime
        }
    }
}

struct WatchLoanTreatmentRequest: Codable, Equatable, Hashable {
    /// A live request older than this was decided on a state that has moved on.
    static let liveLifetime: TimeInterval = 30
    /// How long the watch waits for a running bolus, such as an SMB, before a manual one; the pump refuses one meanwhile.
    static let bolusWaitLimit: TimeInterval = 120
    /// An override or temp target that arrives this late is no longer what the user asked for.
    static let queuedLifetime: TimeInterval = 5 * 60

    let requestID: UUID
    /// The phone's clock; the loan start checked both clocks agree.
    let issuedAt: Date
    let treatment: WatchLoanTreatment
    /// For a remote command the phone passes on: its key (`WatchLoanRemoteCommand.key`). The sender may also have sent
    /// it straight to the watch, which acts on one copy (`WatchLoanRemoteLedger`).
    var remoteCommandKey: String? = nil

    /// Either way: a request dated far ahead is as untrustworthy as a stale one.
    func isExpired(at now: Date) -> Bool {
        guard let lifetime = treatment.lifetime else { return false }
        return abs(now.timeIntervalSince(issuedAt)) > lifetime
    }
}

enum WatchLoanTreatmentOutcome: Codable, Equatable, Hashable {
    case done
    /// The watch didn't run it; `reason` is the watch's own text for the user.
    case refused(reason: String)
    /// Sent to the pump without an answer: counted as given, and never sent again.
    case unconfirmed
    /// A remote command the watch got straight from the sender first and answered there: this is how it went. The
    /// phone tells the sender nothing more.
    indirect case answeredSender(WatchLoanTreatmentOutcome)
}

/// Stop (watch to phone) and revoke (phone to watch). Its wire format never changes, so any protocol version
/// can parse it: only add optional keys. `released` confirms the stopped watch let go of the pod; absent means false.
struct WatchLoanStop: Codable, Equatable, Hashable {
    enum Kind: String, Codable, Equatable, Hashable {
        case stop
        case revoke
    }

    let kind: Kind
    let epoch: Int64
    let released: Bool

    init(kind: Kind, epoch: Int64, released: Bool = false) {
        self.kind = kind
        self.epoch = epoch
        self.released = released
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        epoch = try container.decode(Int64.self, forKey: .epoch)
        released = try container.decodeIfPresent(Bool.self, forKey: .released) ?? false
    }
}

struct WatchLoanEnvelope: Codable, Equatable {
    static let currentProtocolVersion = 1

    let protocolVersion: Int
    let messageID: UUID
    let sentAt: Date
    let message: WatchLoanMessage
}

enum WatchLoanWire {
    enum Decoded: Equatable {
        case stop(WatchLoanStop)
        case message(WatchLoanEnvelope)
        case unsupportedVersion(Int)
        case malformed
    }

    private struct StopWrapper: Codable {
        let stop: WatchLoanStop
    }

    private struct VersionProbe: Decodable {
        let protocolVersion: Int
    }

    /// The parts of an envelope that never change, so a hand-back still works across versions.
    private struct HandBackProbe: Decodable {
        struct Message: Decodable {
            let epoch: Int64
            let kind: [String: [String: Int]]
        }

        let protocolVersion: Int
        let messageID: UUID
        let sentAt: Date
        let message: Message
    }

    static func encode(_ envelope: WatchLoanEnvelope) throws -> Data {
        try JSONEncoder().encode(envelope)
    }

    static func encode(_ stop: WatchLoanStop) throws -> Data {
        try JSONEncoder().encode(StopWrapper(stop: stop))
    }

    static func decode(_ data: Data) -> Decoded {
        let decoder = JSONDecoder()
        if let wrapper = try? decoder.decode(StopWrapper.self, from: data) {
            return .stop(wrapper.stop)
        }
        guard let probe = try? decoder.decode(VersionProbe.self, from: data) else { return .malformed }
        guard probe.protocolVersion == WatchLoanEnvelope.currentProtocolVersion else {
            return handBack(in: data) ?? .unsupportedVersion(probe.protocolVersion)
        }
        guard let envelope = try? decoder.decode(WatchLoanEnvelope.self, from: data) else { return .malformed }
        return .message(envelope)
    }

    private static func handBack(in data: Data) -> Decoded? {
        guard let probe = try? JSONDecoder().decode(HandBackProbe.self, from: data) else { return nil }
        let kind: WatchLoanMessage.Kind
        switch Array(probe.message.kind.keys) {
        case ["handBack"]: kind = .handBack
        case ["handBackAck"]: kind = .handBackAck
        default: return nil
        }
        return .message(WatchLoanEnvelope(
            protocolVersion: probe.protocolVersion,
            messageID: probe.messageID,
            sentAt: probe.sentAt,
            message: WatchLoanMessage(epoch: probe.message.epoch, kind: kind)
        ))
    }
}

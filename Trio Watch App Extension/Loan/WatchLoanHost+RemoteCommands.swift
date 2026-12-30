import CryptoKit
import Foundation

/// Remote commands (LoopFollow) sent straight to the watch while it holds the pump.
///
/// The sender sends each command to the phone and, with the watch's push token from the profile, to the watch too:
/// the watch may be away from the phone. The phone passes its copy on (`TrioRemoteControl.relayToWatch`) with the
/// command's key, and the watch runs one of the two (`WatchLoanRemoteLedger`): the one that comes first.
///
/// The phone's copy is the one to run whenever it can come: the phone checks against Nightscout's own records and may
/// have refused it. The phone tells the watch of every command it has during the loan (`WatchLoanRemoteCommandSeen`),
/// and the watch runs a copy straight from the sender only when, after waiting for the phone's word, it hasn't heard
/// from the phone for 2 minutes, and never one sent before the loan started, which the phone handled or passes on. Such a copy gets the phone's checks here: the time window, max
/// carbs, fat and protein, the presets, and the phone's remote treatment guard on the phone's records at the grant
/// and the loan's (`WatchLoanRemoteGuard`). It then runs as a treatment from the phone does (`run`), with the watch's
/// own checks, and the watch answers the sender itself.
extension WatchLoanHost {
    /// How long a copy straight from the sender always waits for the phone's, or the phone's word that it has it.
    static let phoneCopyWait: TimeInterval = 10
    /// The phone counts as away once the watch hasn't heard from it this long. `isReachable` alone is often false with
    /// the phone beside the watch: in the background, and right after a push woke the app.
    static let phoneSilentFor: TimeInterval = 2 * 60
    /// How long a step's outcome is waited for. A push wake is short; a bolus answers once the pump took it.
    static let remoteStepWait: TimeInterval = 25
    /// As the phone (`TrioRemoteControl.watchMealNowTolerance` and `watchMealBolusMaxWait`).
    static let remoteMealNowTolerance: TimeInterval = 5 * 60
    static let remoteMealBolusMaxWait: TimeInterval = 60

    private func remoteLog(_ line: String) {
        WatchLogger.shared.info(.treatments, "Remote command (straight to the watch): \(line)")
    }

    // MARK: - The copy straight from the sender

    func handleRemoteCommandPush(_ encrypted: String) async {
        await loaded.value
        let held = env.beginActivity("Trio remote command")
        defer { held.end() }
        guard case let .holding(epoch) = state, let snapshot else {
            return remoteLog("Trio on Watch doesn't hold the pump: left to the iPhone")
        }
        guard let secret = snapshot.remoteControl?.sharedSecret, !secret.isEmpty else {
            return remoteLog("no shared secret: remote control was off on the iPhone when Trio on Watch started")
        }
        let command: WatchLoanRemoteCommand
        do {
            command = try WatchLoanRemoteCommand.open(encrypted, secret: secret)
        } catch {
            return remoteLog(
                (error as? WatchLoanRemoteCommand.OpenError) == .wrongSecret
                    ? "couldn't open it: the shared secret differs from the sender's" : "unreadable"
            )
        }
        guard WatchLoanRemoteCommand.runOnWatch.contains(command.commandType) else {
            return remoteLog("\(command.commandType): waits for the iPhone")
        }
        // sent before the loan started: the phone ran it, or passes it on
        guard command.timestamp >= snapshot.phoneTime.timeIntervalSince1970 + WatchLoanRemoteCommand.futureTolerance else {
            return remoteLog("\(command.commandType): sent before Trio on Watch started, left to the iPhone")
        }
        guard !remoteLedgerUnreadable else {
            return remoteLog("\(command.commandType): the remote commands couldn't be read, left to the iPhone")
        }
        let key = command.key
        // the phone's copy, or its word that it has the command: it checks against Nightscout's records
        var waited: TimeInterval = 0
        while remoteLedger.entry(key) == nil, waited < Self.phoneCopyWait {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            waited += 1
        }
        guard remoteLedger.entry(key) == nil else {
            return remoteLog("\(command.commandType): already handled through the iPhone")
        }
        let silentFor = WatchLoanRuntime.lastPhoneContactAt.map { env.now().timeIntervalSince($0) } ?? .infinity
        guard !env.transport.isReachable, silentFor >= Self.phoneSilentFor else {
            return remoteLog("\(command.commandType): the iPhone was heard \(Int(silentFor)) s ago, left to it")
        }
        guard case .holding(epoch) = state else {
            return remoteLog("\(command.commandType): Trio on Watch no longer holds the pump, left to the iPhone")
        }
        let notSaved = "Trio on Watch could not save it. Nothing was done."
        switch await claimRemoteCommand(key, via: .direct, willAnswerSender: command.returnNotification != nil) {
        case .claimed:
            break
        case .taken:
            return remoteLog("\(command.commandType): already handled through the iPhone")
        case .notSaved:
            // claimed in memory only: the phone's copy gets this refusal too
            remoteLedger.record(key, outcome: .refused(reason: notSaved))
            _ = await answerSender(command, success: false, message: notSaved)
            return
        }
        remoteLog("\(command.commandType), sent \(Int(env.now().timeIntervalSince1970 - command.timestamp)) s ago")

        let result = await runRemoteCommand(command, epoch: epoch, snapshot: snapshot)
        let answered = await answerSender(command, success: result.success, message: result.message)
        remoteLedger.record(key, outcome: result.outcome, senderAnswered: answered)
        try? await saveRemoteLedger()
    }

    private struct RemoteResult {
        var outcome: WatchLoanTreatmentOutcome
        var success: Bool
        var message: String

        static func refused(_ message: String) -> RemoteResult {
            RemoteResult(outcome: .refused(reason: message), success: false, message: message)
        }
    }

    /// The phone's checks for a command it passes on, then the steps one after another, as the phone sends them.
    private func runRemoteCommand(
        _ command: WatchLoanRemoteCommand,
        epoch: Int64,
        snapshot: WatchLoanSnapshot
    ) async -> RemoteResult {
        let now = env.now()
        if let rejection = command.timestampRejection(now: now) { return .refused(rejection) }
        let guardRecords = records.remoteGuardRecords()
        func bolusRejection(_ units: Decimal) -> String? {
            WatchLoanRemoteGuard.bolusRejection(
                requested: units,
                command: command,
                history: snapshot.remoteGuardHistory,
                loanDoses: guardRecords.doses,
                now: now
            )
        }

        switch command.commandType {
        case "bolus":
            guard let units = command.bolusAmount, units > 0 else {
                return .refused("Command rejected: bolus amount is missing or invalid.")
            }
            if let rejection = bolusRejection(units) { return .refused(rejection) }
            return await runRemoteSteps([.bolus(units: units, carbs: 0)], epoch: epoch)

        case "meal":
            if (command.fat ?? 0) > 0 || (command.protein ?? 0) > 0 {
                return .refused("Trio on Watch is running: fat and protein can't be entered until it ends. Nothing was saved.")
            }
            let grams = Decimal(max(command.carbs ?? 0, 0))
            let units = command.bolusAmount ?? 0
            guard grams > 0 || units > 0 else { return .refused("Command rejected: no carbs and no bolus.") }
            let maxCarbs = snapshot.bolusCalculator.maxCarbs
            if grams > maxCarbs {
                return .refused("Command rejected: carbs amount (\(grams)g) exceeds the maximum allowed (\(maxCarbs)g).")
            }
            if grams > 0, let rejection = WatchLoanRemoteGuard.carbsRejection(
                command: command,
                history: snapshot.remoteGuardHistory,
                loanCarbs: guardRecords.carbs,
                now: now
            ) {
                return .refused(rejection)
            }
            if units > 0, let rejection = bolusRejection(units) { return .refused(rejection) }
            let at = command.scheduledTime.map { Date(timeIntervalSince1970: $0) } ?? now
            if units <= 0 { return await runRemoteSteps([.carbs(grams: grams, at: at)], epoch: epoch) }
            if grams <= 0 { return await runRemoteSteps([.bolus(units: units, carbs: 0)], epoch: epoch) }
            if abs(at.timeIntervalSince(now)) <= Self.remoteMealNowTolerance {
                // in one step, as the watch's own Bolus button does
                return await runRemoteSteps([.bolus(units: units, carbs: grams)], epoch: epoch)
            }
            // carbs at another time: those first, then the bolus alone, only once the carbs are saved
            return await runRemoteSteps([.carbs(grams: grams, at: at), .bolus(units: units, carbs: 0)], epoch: epoch)

        case "start_override":
            guard let name = command.overrideName, !name.isEmpty else {
                return .refused("Command rejected: override name is missing.")
            }
            guard let preset = snapshot.overridePresets.first(where: { $0.name == name }) else {
                return .refused("Command rejected: no override preset named \"\(name)\".")
            }
            return await runRemoteSteps([.startAdjustment(.override, presetID: preset.id)], epoch: epoch)

        case "temp_target":
            guard let target = command.target, let duration = command.duration else {
                return .refused("Command rejected: temp target or duration is missing.")
            }
            guard let preset = snapshot.tempTargetPresets.first(where: {
                $0.target == Decimal(target) && $0.duration == Decimal(duration)
            }) else {
                return .refused(
                    "Trio on Watch is running: only a temp target preset can be started, and none has \(target) mg/dL for \(duration) minutes."
                )
            }
            return await runRemoteSteps([.startAdjustment(.tempTarget, presetID: preset.id)], epoch: epoch)

        case "cancel_override":
            return await runRemoteSteps([.cancelOverride], epoch: epoch)

        case "cancel_temp_target":
            return await runRemoteSteps([.cancelTempTarget], epoch: epoch)

        default:
            return .refused("Trio on Watch is running. This remote command waits until it ends.")
        }
    }

    /// Each step only once the one before is done; the answer is worded as the phone's (`TrioRemoteControl.answer`).
    private func runRemoteSteps(_ steps: [WatchLoanTreatment], epoch: Int64) async -> RemoteResult {
        var carbsSaved = false
        var startedAt = env.now()
        for (index, step) in steps.enumerated() {
            if index > 0, env.now().timeIntervalSince(startedAt) > Self.remoteMealBolusMaxWait {
                return .refused(
                    "Carbs were saved. The bolus was not sent: saving the carbs on Apple Watch took too long. Check Trio before sending it again."
                )
            }
            startedAt = env.now()
            let outcome = await runRemoteStep(step, epoch: epoch)
            let carbsNote = carbsSaved ? "Carbs were saved. " : ""
            switch outcome {
            case .done?:
                if index < steps.count - 1 {
                    if case .carbs = step { carbsSaved = true }
                    continue
                }
                return RemoteResult(outcome: .done, success: true, message: Self.remoteDoneMessage(step))
            case let .refused(reason)?:
                return RemoteResult(
                    outcome: .refused(reason: reason),
                    success: false,
                    message: carbsNote + "Apple Watch didn't run it: \(reason)"
                )
            case .unconfirmed?,
                 .answeredSender?,
                 nil:
                // an unanswered bolus is "may have been given", never "not given"
                let message: String
                if case .bolus = step {
                    message = carbsNote + "Bolus may have been delivered. Check the history before sending another bolus."
                } else {
                    message = carbsNote + "No answer from the pump yet. Check Trio before sending it again."
                }
                return RemoteResult(outcome: .unconfirmed, success: false, message: message)
            }
        }
        return .refused("Command rejected: nothing to do.")
    }

    /// One step through the same path as a treatment from the phone; nil when no outcome came in time.
    private func runRemoteStep(_ step: WatchLoanTreatment, epoch: Int64) async -> WatchLoanTreatmentOutcome? {
        let request = WatchLoanTreatmentRequest(requestID: UUID(), issuedAt: env.now(), treatment: step)
        let once = RemoteStepOnce()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.remoteStepWait * 1_000_000_000))
            once.resume(nil)
        }
        return await withCheckedContinuation { continuation in
            once.set(continuation)
            Task { @MainActor in
                await self.run(request, epoch: epoch, toPhone: false) { outcome in
                    WatchLogger.shared.info(.treatments, "Remote command \(Self.name(step)): \(outcome)")
                    once.resume(outcome)
                }
            }
        }
    }

    private static func remoteDoneMessage(_ step: WatchLoanTreatment) -> String {
        switch step {
        case .bolus: return "Bolus started by Apple Watch"
        case .carbs: return "Carbs saved on Apple Watch"
        // pen or syringe insulin: no remote command sends it, so never reached; listed for the switch
        case .externalInsulin: return "External insulin logged on Apple Watch"
        case .startAdjustment(.override, _): return "Override started on Apple Watch"
        case .startAdjustment(.tempTarget, _): return "Temp target started on Apple Watch"
        case .cancelOverride: return "Override cancelled on Apple Watch"
        case .cancelTempTarget: return "Temp target cancelled on Apple Watch"
        case .cancelBolus,
             .resume,
             .suspend: return "Done on Apple Watch"
        }
    }

    // MARK: - The copy the phone passes on

    /// The phone has the command (`WatchLoanRemoteCommandSeen`): the copy straight from the sender is left to it.
    func remoteCommandSeenByPhone(_ key: String) async {
        switch await claimRemoteCommand(key, via: .phone) {
        case .claimed:
            WatchLogger.shared.debug(.treatments, "Remote command: the iPhone has it")
        case .taken:
            break
        case .notSaved:
            // a relaunch would forget it: until then copies straight from the sender are left to the phone
            remoteLedgerUnreadable = true
        }
    }

    /// Nil when the phone's copy is the first: it is claimed and runs. Else the first copy's outcome, once it is known
    /// (`answeredSender` when the sender has the watch's own answer). One still running when the phone's wait ends is
    /// unconfirmed: `answeredSender` when the watch answers the sender itself once it is done.
    func remoteCopyAnswer(_ key: String) async -> WatchLoanTreatmentOutcome? {
        if remoteLedger.entry(key) == nil {
            switch await claimRemoteCommand(key, via: .phone) {
            case .claimed:
                return nil
            case .taken:
                // the other copy came first after all: answered below
                break
            case .notSaved:
                return .refused(reason: "Trio on Watch could not save it. Nothing was done.")
            }
        }
        // a meal's next step from the phone's copy
        guard remoteLedger.entry(key)?.via == .direct else { return nil }
        var waited: TimeInterval = 0
        while remoteLedger.entry(key)?.outcome == nil, waited < Self.remoteStepWait {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            waited += 1
        }
        guard let entry = remoteLedger.entry(key) else { return .unconfirmed }
        guard let outcome = entry.outcome else { return entry.willAnswerSender ? .answeredSender(.unconfirmed) : .unconfirmed }
        return entry.senderAnswered ? .answeredSender(outcome) : outcome
    }

    private enum Claim {
        case claimed
        /// The other copy came first.
        case taken
        /// Claimed, but not saved: nothing may run, since a relaunch would forget the claim.
        case notSaved
    }

    /// Saved before anything runs, so a relaunch doesn't run the other copy.
    private func claimRemoteCommand(_ key: String, via: WatchLoanRemoteLedger.Via, willAnswerSender: Bool = false) async -> Claim {
        guard remoteLedger.claim(key, via: via, at: env.now(), willAnswerSender: willAnswerSender) else { return .taken }
        do {
            try await saveRemoteLedger()
            return .claimed
        } catch {
            return .notSaved
        }
    }

    private func saveRemoteLedger() async throws {
        let (files, ledger) = (env.files, remoteLedger)
        do { try await WatchLoanFiles.io { try files.save(ledger, to: .remoteCommands) } } catch {
            WatchLogger.shared.warning(.treatments, "Saving the remote commands failed", error: error)
            throw error
        }
    }

    // MARK: - Answering the sender

    /// As the phone's `RemoteNotificationResponseManager`. True once Apple took it.
    private func answerSender(_ command: WatchLoanRemoteCommand, success: Bool, message: String) async -> Bool {
        remoteLog(success ? "done: \(message)" : "refused: \(message)")
        guard let info = command.returnNotification, !info.deviceToken.isEmpty else {
            remoteLog("no address for the answer")
            return false
        }
        guard let jwt = Self.apnsToken(keyID: info.keyId, teamID: info.teamId, pem: info.apnsKey) else {
            remoteLog("couldn't sign the answer")
            return false
        }
        let host = info.productionEnvironment ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(info.deviceToken)") else { return false }
        let body = RemoteAnswer(
            aps: .init(alert: .init(title: success ? "Command Successful" : "Command Failed", body: message)),
            commandStatus: success ? "success" : "failed",
            commandType: command.commandType,
            timestamp: Date().timeIntervalSince1970,
            commandId: command.commandId,
            mealId: command.mealId,
            result: success ? nil : "rejected"
        )
        // well inside the push's wake: a hung request would outlast it
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.httpBody = try? JSONEncoder().encode(body)
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue("0", forHTTPHeaderField: "apns-expiration")
        request.setValue(info.bundleId, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            remoteLog(status == 200 ? "answer sent" : "answer refused by Apple (HTTP \(status))")
            return status == 200
        } catch {
            remoteLog("answer not sent: \(error.localizedDescription)")
            return false
        }
    }

    /// Apple's ES256 token for the sender's key, as the phone's `APNSJWTManager`; the key comes with the command and
    /// isn't kept.
    static func apnsToken(keyID: String, teamID: String, pem: String) -> String? {
        let key: P256.Signing.PrivateKey
        if let parsed = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
            key = parsed
        } else {
            // a key pasted without its line breaks
            let base64 = pem
                .replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
                .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
                .components(separatedBy: .whitespacesAndNewlines).joined()
            guard let der = Data(base64Encoded: base64), let parsed = try? P256.Signing.PrivateKey(derRepresentation: der)
            else { return nil }
            key = parsed
        }
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        guard let header = try? JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID]),
              let claims = try? JSONSerialization.data(withJSONObject: ["iss": teamID, "iat": Int(Date().timeIntervalSince1970)])
        else { return nil }
        let input = "\(base64URL(header)).\(base64URL(claims))"
        guard let signature = try? key.signature(for: Data(input.utf8)) else { return nil }
        return "\(input).\(base64URL(signature.rawRepresentation))"
    }
}

/// The answer, as the phone's (`RemoteNotificationResponseManager.NotificationPayload`).
private struct RemoteAnswer: Encodable {
    struct APS: Encodable {
        struct Alert: Encodable {
            let title: String
            let body: String
        }

        let alert: Alert
        let sound = "default"
    }

    let aps: APS
    let commandStatus: String
    let commandType: String
    let timestamp: TimeInterval
    let commandId: String?
    let mealId: String?
    let result: String?

    enum CodingKeys: String, CodingKey {
        case aps
        case commandStatus = "command_status"
        case commandType = "command_type"
        case timestamp
        case commandId = "command_id"
        case mealId = "meal_id"
        case result
    }
}

/// Resumes its continuation once: with the outcome, or empty when the wait runs out first. Either may come first,
/// also before the continuation is set.
@MainActor private final class RemoteStepOnce {
    private var continuation: CheckedContinuation<WatchLoanTreatmentOutcome?, Never>?
    private var result: WatchLoanTreatmentOutcome??

    func set(_ continuation: CheckedContinuation<WatchLoanTreatmentOutcome?, Never>) {
        if let result {
            continuation.resume(returning: result)
        } else {
            self.continuation = continuation
        }
    }

    func resume(_ value: WatchLoanTreatmentOutcome?) {
        guard result == nil else { return }
        result = .some(value)
        continuation?.resume(returning: value)
        continuation = nil
    }
}

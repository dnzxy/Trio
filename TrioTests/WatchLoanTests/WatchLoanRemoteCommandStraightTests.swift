import CryptoKit
import Foundation
import Testing

@testable import Trio

/// Remote commands sent straight to the watch while it holds the pump (`WatchLoanRemoteCommand`): the same key for both
/// copies, opening one, which copy runs, and the remote treatment guard on what the watch knows.
@Suite("Trio on Watch: remote commands straight to the watch") struct WatchLoanRemoteCommandStraightTests {
    private static func json(commandID: String?, bolus: String = "1.35", type: String = "meal") -> String {
        let id = commandID.map { "\"command_id\": \"\($0)\"," } ?? ""
        return """
        {"user": "LoopFollow", "command_type": "\(type)", "timestamp": 1766844000.25, "bolus_amount": \(bolus),
         "carbs": 30, "fat": 0, "protein": 0, "scheduled_time": 1766843940.5, \(id)
         "return_notification": {"production_environment": false, "device_token": "ab", "bundle_id": "b",
         "team_id": "t", "key_id": "k", "apns_key": "p"}}
        """
    }

    @Test("The phone's copy and the copy straight to the watch have the same key", arguments: [nil, "A1B2"])
    func sameKey(commandID: String?) throws {
        let data = Data(Self.json(commandID: commandID).utf8)
        let phone = try JSONDecoder().decode(CommandPayload.self, from: data)
        let watch = try JSONDecoder().decode(WatchLoanRemoteCommand.self, from: data)
        #expect(HandledRemoteCommands.key(of: phone) == watch.key)
        #expect(watch.key.hasPrefix(commandID == nil ? "content:" : "id:"))
    }

    @Test("Another bolus amount is another command") func otherAmount() throws {
        let one = try JSONDecoder().decode(WatchLoanRemoteCommand.self, from: Data(Self.json(commandID: nil).utf8))
        let other = try JSONDecoder().decode(
            WatchLoanRemoteCommand.self,
            from: Data(Self.json(commandID: nil, bolus: "1.4").utf8)
        )
        #expect(one.key != other.key)
    }

    @Test("Opened with the shared secret, as the phone's SecureMessenger seals it") func open() throws {
        let secret = "correct horse"
        let key = SymmetricKey(data: SHA256.hash(data: Data(secret.utf8)))
        let sealed = try AES.GCM.seal(Data(Self.json(commandID: "C").utf8), using: key)
        let encrypted = try #require(sealed.combined).base64EncodedString()
        let command = try WatchLoanRemoteCommand.open(encrypted, secret: secret)
        #expect(command.commandType == "meal")
        #expect(command.bolusAmount == Decimal(string: "1.35"))
        #expect(command.returnNotification?.deviceToken == "ab")
        #expect(throws: WatchLoanRemoteCommand.OpenError.wrongSecret) {
            try WatchLoanRemoteCommand.open(encrypted, secret: "other")
        }
        #expect(throws: WatchLoanRemoteCommand.OpenError.unreadable) {
            try WatchLoanRemoteCommand.open("not base64", secret: secret)
        }
    }

    @Test("The time window is the phone's") func timeWindow() throws {
        let command = try JSONDecoder().decode(WatchLoanRemoteCommand.self, from: Data(Self.json(commandID: nil).utf8))
        let sent = Date(timeIntervalSince1970: command.timestamp)
        #expect(command.timestampRejection(now: sent.addingTimeInterval(700)) == nil)
        #expect(command.timestampRejection(now: sent.addingTimeInterval(721))?.contains("too old") == true)
        #expect(command.timestampRejection(now: sent.addingTimeInterval(-121))?.contains("future") == true)
        #expect(WatchLoanRemoteCommand.timeWindow == TrioRemoteControl.timeWindow)
        #expect(WatchLoanRemoteCommand.futureTolerance == TrioRemoteControl.futureTolerance)
    }

    @Test("The watch runs the commands the phone passes on during a loan") func runOnWatch() {
        for type in TrioRemoteControl.CommandType.allCases {
            #expect(WatchLoanRemoteCommand.runOnWatch.contains(type.rawValue) == type.goesToWatchDuringLoan, "\(type)")
        }
    }

    // MARK: - Which copy runs

    @Test("The first copy claims the command; the second doesn't, until the retention ends") func ledger() {
        var ledger = WatchLoanRemoteLedger()
        let now = Date()
        #expect(ledger.claim("k", via: .direct, at: now))
        #expect(!ledger.claim("k", via: .phone, at: now.addingTimeInterval(5)))
        #expect(ledger.entry("k")?.via == .direct)
        ledger.record("k", outcome: .done, senderAnswered: true)
        #expect(ledger.entry("k")?.outcome == .done)
        #expect(ledger.entry("k")?.senderAnswered == true)
        #expect(ledger.claim("k", via: .phone, at: now.addingTimeInterval(WatchLoanRemoteLedger.retention + 1)))
    }

    @Test("The ledger survives a relaunch") func ledgerCodable() throws {
        var ledger = WatchLoanRemoteLedger()
        _ = ledger.claim("k", via: .direct, at: Date(timeIntervalSince1970: 1000))
        ledger.record("k", outcome: .answeredSender(.refused(reason: "Max IOB")))
        let decoded = try JSONDecoder().decode(WatchLoanRemoteLedger.self, from: JSONEncoder().encode(ledger))
        #expect(decoded == ledger)
    }

    @Test("A request without a key, from an older phone build, still decodes") func requestWithoutKey() throws {
        let request = WatchLoanTreatmentRequest(requestID: UUID(), issuedAt: Date(), treatment: .cancelOverride)
        let decoded = try JSONDecoder().decode(WatchLoanTreatmentRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.remoteCommandKey == nil)
        let keyed = WatchLoanTreatmentRequest(requestID: UUID(), issuedAt: Date(), treatment: .cancelOverride, remoteCommandKey: "k")
        #expect(try JSONDecoder().decode(WatchLoanTreatmentRequest.self, from: JSONEncoder().encode(keyed)) == keyed)
    }

    // MARK: - The phone's side of a copy the watch answered itself

    @Test("Answered straight to the sender: done or not as the watch's outcome") func answeredSender() {
        let done = WatchLoanCoordinator.TreatmentRelayResult.answeredSender(.done)
        #expect(done.plain == .answered(.done))
        #expect(done.isDone)
        #expect(!WatchLoanCoordinator.TreatmentRelayResult.answeredSender(.refused(reason: "No")).isDone)
        #expect(WatchLoanCoordinator.TreatmentRelayResult.answered(.answeredSender(.unconfirmed)).plain == .answered(.unconfirmed))
    }

    @Test("A bolus the watch answered straight to the sender stays pending as the watch's outcome says") func pending() {
        #expect(TrioRemoteControl.keepsPendingWatchBolus(after: .answeredSender(.done)))
        #expect(TrioRemoteControl.keepsPendingWatchBolus(after: .answeredSender(.unconfirmed)))
        #expect(!TrioRemoteControl.keepsPendingWatchBolus(after: .answeredSender(.refused(reason: "No"))))
    }

    // MARK: - The remote treatment guard on the watch

    private let loanStart = Date(timeIntervalSince1970: 1_000_000)
    private var sentAt: Date { loanStart.addingTimeInterval(3600) }
    private var now: Date { sentAt.addingTimeInterval(30) }

    private func dose(_ minutesBeforeSent: Double, _ units: Decimal, inNightscout: Double? = nil) -> WatchLoanRemoteGuard.Record {
        WatchLoanRemoteGuard.Record(
            date: sentAt.addingTimeInterval(-minutesBeforeSent * 60),
            amount: units,
            inNightscoutAt: inNightscout.map { sentAt.addingTimeInterval(-$0 * 60) }
        )
    }

    @Test("A bolus in Nightscout before the command was sent was seen by the sender") func knownBolus() {
        let doses = [dose(10, 2, inNightscout: 8)]
        #expect(WatchLoanRemoteGuard.bolusRejection(requested: 1, doses: doses, sentAt: sentAt, loanStart: loanStart, now: now) == nil)
    }

    @Test("A bolus not in Nightscout yet, or only after the command was sent, wasn't seen") func unseenBolus() {
        for doses in [[dose(3, 0.5)], [dose(3, 0.5, inNightscout: -0.5)]] {
            let message = WatchLoanRemoteGuard.bolusRejection(
                requested: 1,
                doses: doses,
                sentAt: sentAt,
                loanStart: loanStart,
                now: now
            )
            #expect(message?.contains("0.5 U") == true)
        }
    }

    @Test("A bolus after the command was sent stops it, Nightscout or not") func bolusAfterSent() {
        let doses = [dose(-0.2, 1, inNightscout: -0.1)]
        #expect(WatchLoanRemoteGuard.bolusRejection(requested: 1, doses: doses, sentAt: sentAt, loanStart: loanStart, now: now) != nil)
    }

    @Test("Unseen insulin under a fifth of the bolus doesn't stop it, as on the phone") func threshold() {
        let doses = [dose(2, 0.1)]
        #expect(WatchLoanRemoteGuard.bolusRejection(requested: 1, doses: doses, sentAt: sentAt, loanStart: loanStart, now: now) == nil)
        #expect(WatchLoanRemoteGuard.bolusRejection(requested: 0.5, doses: doses, sentAt: sentAt, loanStart: loanStart, now: now) != nil)
        #expect(WatchLoanRemoteGuard.unknownInsulinThreshold == RemoteTreatmentGuard.unknownInsulinThreshold)
    }

    @Test("Doses from before the loan or the lookback don't count") func window() {
        let before = WatchLoanRemoteGuard.Record(date: loanStart.addingTimeInterval(-60), amount: 3, inNightscoutAt: nil)
        #expect(WatchLoanRemoteGuard.bolusRejection(requested: 1, doses: [before], sentAt: sentAt, loanStart: loanStart, now: now) == nil)
    }

    @Test("Carbs the sender didn't see stop a meal; carbs dated ahead only by Nightscout") func carbs() {
        let unseen = [dose(2, 20)]
        #expect(WatchLoanRemoteGuard.carbsRejection(carbs: unseen, sentAt: sentAt, loanStart: loanStart, now: now)?.contains("20 g") == true)
        let known = [dose(20, 20, inNightscout: 15)]
        #expect(WatchLoanRemoteGuard.carbsRejection(carbs: known, sentAt: sentAt, loanStart: loanStart, now: now) == nil)
        let later = now.addingTimeInterval(1800)
        let scheduledKnown = [WatchLoanRemoteGuard.Record(date: later, amount: 15, inNightscoutAt: sentAt.addingTimeInterval(-60))]
        #expect(WatchLoanRemoteGuard.carbsRejection(carbs: scheduledKnown, sentAt: sentAt, loanStart: loanStart, now: now) == nil)
        let scheduledUnseen = [WatchLoanRemoteGuard.Record(date: later, amount: 15, inNightscoutAt: nil)]
        #expect(WatchLoanRemoteGuard.carbsRejection(carbs: scheduledUnseen, sentAt: sentAt, loanStart: loanStart, now: now) != nil)
    }
}

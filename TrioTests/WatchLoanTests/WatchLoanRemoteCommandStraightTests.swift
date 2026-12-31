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
        #expect(command.knownThroughId == nil)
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

    private let grant = Date(timeIntervalSince1970: 1_800_000_000)
    private var sentAt: Date { grant.addingTimeInterval(3600) }
    private var now: Date { sentAt.addingTimeInterval(30) }

    /// A Nightscout `_id` inserted at `date`.
    private func objectId(_ date: Date, _ suffix: String = "0000000000000001") -> String {
        let hex = String(Int(date.timeIntervalSince1970), radix: 16)
        return String(repeating: "0", count: 8 - hex.count) + hex + suffix
    }

    private func command(marker: Date?) throws -> WatchLoanRemoteCommand {
        let known = marker.map { "\"known_through_id\": \"\(objectId($0))\"," } ?? ""
        let json = """
        {"command_type": "bolus", "timestamp": \(sentAt.timeIntervalSince1970), \(known) "bolus_amount": 1}
        """
        return try JSONDecoder().decode(WatchLoanRemoteCommand.self, from: Data(json.utf8))
    }

    private var history: WatchLoanRemoteGuard.PhoneHistory {
        WatchLoanRemoteGuard.PhoneHistory(
            boluses: [],
            carbs: [],
            markerRuleStart: grant.addingTimeInterval(-86400),
            isUploadEnabled: true,
            takenAt: grant
        )
    }

    private func loan(_ minutesBeforeSent: Double, _ units: Decimal, uploaded: Double? = nil) -> WatchLoanRemoteGuard.LoanRecord {
        WatchLoanRemoteGuard.LoanRecord(
            date: sentAt.addingTimeInterval(-minutesBeforeSent * 60),
            amount: units,
            uploadedByWatchAt: uploaded.map { sentAt.addingTimeInterval(-$0 * 60) }
        )
    }

    private func bolus(
        _ command: WatchLoanRemoteCommand,
        loan: [WatchLoanRemoteGuard.LoanRecord] = [],
        history: WatchLoanRemoteGuard.PhoneHistory? = nil,
        uploads: Bool = true,
        requested: Decimal = 1
    ) -> String? {
        var history = history ?? self.history
        history.isUploadEnabled = uploads
        return WatchLoanRemoteGuard.bolusRejection(
            requested: requested,
            command: command,
            history: history,
            loanDoses: loan,
            now: now
        )
    }

    @Test("Without a marker, as the phone: only what came after the command was sent") func noMarker() throws {
        let command = try command(marker: nil)
        #expect(bolus(command, loan: [loan(3, 2)]) == nil)
        #expect(bolus(command, loan: [loan(-0.2, 1)]) != nil)
    }

    @Test("With a marker, a loan dose the watch didn't see reach Nightscout before it counts") func notUploaded() throws {
        let command = try command(marker: sentAt.addingTimeInterval(-120))
        #expect(bolus(command, loan: [loan(10, 0.5)])?.contains("not been uploaded") == true)
        // uploaded a minute or more before the newest treatment the sender had seen
        #expect(bolus(command, loan: [loan(10, 0.5, uploaded: 4)]) == nil)
        #expect(bolus(command, loan: [loan(10, 0.5, uploaded: 1.5)]) != nil)
    }

    @Test("The phone's records at the grant count by their Nightscout _id, as on the phone") func phoneRecords() throws {
        let marker = grant.addingTimeInterval(-60)
        let command = try command(marker: marker)
        func phone(_ id: String?) -> WatchLoanRemoteGuard.PhoneHistory {
            let item = WatchLoanRemoteGuard.PhoneHistory.Item(
                date: grant.addingTimeInterval(-600),
                amount: 2,
                nightscoutId: id,
                createdAt: grant.addingTimeInterval(-600)
            )
            var result = history
            result.boluses = [item]
            return result
        }
        #expect(bolus(command, history: phone(objectId(marker.addingTimeInterval(-60)))) == nil)
        #expect(bolus(command, history: phone(objectId(marker.addingTimeInterval(60)))) != nil)
        // not uploaded at the grant: unknown, also once the marker is past it (the watch's own uploads move it on)
        #expect(bolus(command, history: phone(nil)) != nil)
        let later = try self.command(marker: grant.addingTimeInterval(600))
        #expect(bolus(later, history: phone(nil)) != nil)
    }

    @Test("Without uploads, only the send-time rule, as on the phone") func uploadsOff() throws {
        let command = try command(marker: sentAt.addingTimeInterval(-120))
        #expect(bolus(command, loan: [loan(10, 0.5)], uploads: false) == nil)
    }

    @Test("Unknown insulin under a fifth of the bolus doesn't stop it") func threshold() throws {
        let command = try command(marker: nil)
        #expect(bolus(command, loan: [loan(-0.2, 0.1)]) == nil)
        #expect(bolus(command, loan: [loan(-0.2, 0.1)], requested: 0.5) != nil)
    }

    @Test("Without the phone's history (an older phone build), the marker rule counts everything") func noHistory() throws {
        let command = try command(marker: sentAt.addingTimeInterval(-120))
        let rejection = WatchLoanRemoteGuard.bolusRejection(
            requested: 1,
            command: command,
            history: nil,
            loanDoses: [loan(10, 0.5)],
            now: now
        )
        #expect(rejection != nil)
    }

    @Test("Carbs the sender didn't see stop a meal") func carbs() throws {
        let command = try command(marker: sentAt.addingTimeInterval(-120))
        let unseen = WatchLoanRemoteGuard.carbsRejection(
            command: command,
            history: history,
            loanCarbs: [loan(5, 20)],
            now: now
        )
        #expect(unseen?.contains("20 g") == true)
        let seen = WatchLoanRemoteGuard.carbsRejection(
            command: command,
            history: history,
            loanCarbs: [loan(20, 20, uploaded: 15)],
            now: now
        )
        #expect(seen == nil)
    }
}

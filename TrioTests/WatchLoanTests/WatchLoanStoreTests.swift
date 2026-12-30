import Foundation
import Testing

@testable import Trio

@Suite("Watch loan: persistence and wire format") struct WatchLoanStoreTests {
    typealias F = LoanFixture

    static func temporaryStore<State: Codable>(_: State.Type = PhoneLoanState.self) -> WatchLoanStore<State> {
        WatchLoanStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("watch-loan-\(UUID()).json"))
    }

    @Test("No file loads as nil, which the phone reads as home (today's behaviour)") func missingFile() throws {
        let store: WatchLoanStore<PhoneLoanState> = Self.temporaryStore()
        #expect(try store.load().get() == nil)
        #expect(WatchLoanGate(store: store).phoneState == .initial)
    }

    @Test("Every phone state round-trips", arguments: [
        PhoneLoanState.initial,
        .home(epoch: 5, lastLoan: LoanFixture.superseding(4)),
        .lending(epoch: 4, requestID: LoanFixture.requestA),
        .lent(epoch: 4),
        .takingBack(epoch: 5, loan: LoanRecord(epoch: 4)),
        .takingBack(epoch: Int64(Int32.max) + 10, loan: LoanRecord(epoch: nil))
    ]) func phoneRoundTrip(state: PhoneLoanState) throws {
        let store: WatchLoanStore<PhoneLoanState> = Self.temporaryStore()
        try store.save(state)
        #expect(try store.load().get() == state)
    }

    @Test("Every watch state round-trips", arguments: [
        WatchLoanState.initial,
        .requesting(epoch: 3, requestID: LoanFixture.requestA),
        .holding(epoch: 4),
        .returning(epoch: 4),
        .stopped(epoch: 4, reason: .foreignSession),
        .stopped(epoch: 4, reason: .unconfirmed)
    ]) func watchRoundTrip(state: WatchLoanState) throws {
        let store = Self.temporaryStore(WatchLoanState.self)
        try store.save(state)
        #expect(try store.load().get() == state)
    }

    @Test("A corrupt or truncated file is a failure, never home", arguments: [
        "", "{", "not json", #"{"lent":{"epoch":"four"}}"#, #"{"somethingElse":{}}"#
    ]) func corruptFile(contents: String) throws {
        let store: WatchLoanStore<PhoneLoanState> = Self.temporaryStore()
        try Data(contents.utf8).write(to: store.url)
        if case .success = store.load() { Issue.record("A corrupt file loaded") }
        let gate = WatchLoanGate(store: store)
        #expect(gate.phoneState == .unreadable)
        #expect(!gate.phoneMayCommandPump)
        #expect(!gate.permits("Test"))
    }

    @Test("Saving replaces the file atomically; the last state wins") func overwrite() throws {
        let store: WatchLoanStore<PhoneLoanState> = Self.temporaryStore()
        try store.save(.lent(epoch: 4))
        try store.save(.home(epoch: 5, lastLoan: nil))
        #expect(try store.load().get() == .home(epoch: 5, lastLoan: nil))
    }

    @Test("The phone's file lives in Documents") func phoneLocation() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #expect(WatchLoanStore<PhoneLoanState>.phone.url == documents.appendingPathComponent("watch-loan-state.json"))
    }

    @Test("Envelope round-trips with protocol version, epoch, message id and sent time") func envelope() throws {
        let envelope = WatchLoanEnvelope(
            protocolVersion: WatchLoanEnvelope.currentProtocolVersion,
            messageID: F.requestB,
            sentAt: F.now,
            message: F.message(4, .grant(requestID: F.requestA, expiresAt: F.now.addingTimeInterval(30)))
        )
        #expect(WatchLoanWire.decode(try WatchLoanWire.encode(envelope)) == .message(envelope))
    }

    @Test("Another protocol version is reported, not decoded") func otherVersion() throws {
        for kind in [WatchLoanMessage.Kind.holding, .records, .request(requestID: F.requestA)] {
            let envelope = WatchLoanEnvelope(
                protocolVersion: 2,
                messageID: F.requestB,
                sentAt: F.now,
                message: F.message(4, kind)
            )
            #expect(WatchLoanWire.decode(try WatchLoanWire.encode(envelope)) == .unsupportedVersion(2))
        }
    }

    @Test(
        "Hand-back and its ack decode across protocol versions, so End works through a version skew"
    ) func handBackAcrossVersions() throws {
        for kind in [WatchLoanMessage.Kind.handBack, .handBackAck] {
            let envelope = WatchLoanEnvelope(
                protocolVersion: 2,
                messageID: F.requestB,
                sentAt: F.now,
                message: F.message(4, kind)
            )
            #expect(WatchLoanWire.decode(try WatchLoanWire.encode(envelope)) == .message(envelope))
        }
    }

    @Test("Stop and revoke parse regardless of protocol version and extra fields") func stopEnvelope() throws {
        let revoke = WatchLoanStop(kind: .revoke, epoch: 7)
        #expect(WatchLoanWire.decode(try WatchLoanWire.encode(revoke)) == .stop(revoke))
        let released = WatchLoanStop(kind: .stop, epoch: 7, released: true)
        #expect(WatchLoanWire.decode(try WatchLoanWire.encode(released)) == .stop(released))
        let future = #"{"protocolVersion":99,"stop":{"kind":"stop","epoch":3,"released":false,"reason":"new"},"extra":[1,2]}"#
        #expect(WatchLoanWire.decode(Data(future.utf8)) == .stop(WatchLoanStop(kind: .stop, epoch: 3)))
    }

    @Test("A stop or revoke without the released key still decodes, as not released") func stopWithoutReleased() {
        #expect(
            WatchLoanWire
                .decode(Data(#"{"stop":{"kind":"revoke","epoch":9}}"#.utf8)) == .stop(WatchLoanStop(kind: .revoke, epoch: 9))
        )
        #expect(
            WatchLoanWire
                .decode(Data(#"{"stop":{"kind":"stop","epoch":9}}"#.utf8)) == .stop(WatchLoanStop(kind: .stop, epoch: 9))
        )
    }

    @Test("Epochs past 32 bits survive the wire") func wideEpoch() throws {
        let epoch = Int64(Int32.max) * 4
        let revoke = WatchLoanStop(kind: .revoke, epoch: epoch)
        #expect(WatchLoanWire.decode(try WatchLoanWire.encode(revoke)) == .stop(revoke))
    }

    @Test("Treatment requests and results round-trip, insulin amounts exact") func treatments() throws {
        let treatments: [WatchLoanTreatment] = [
            .bolus(units: Decimal(string: "1.15")!, carbs: 0),
            .bolus(units: Decimal(string: "0.05")!, carbs: Decimal(string: "42.5")!),
            .carbs(grams: 30, at: F.now),
            .externalInsulin(units: Decimal(string: "2.37")!, carbs: 0, at: F.now),
            .startAdjustment(.override, presetID: "preset"),
            .startAdjustment(.tempTarget, presetID: "preset"),
            .cancelOverride,
            .cancelTempTarget,
            .suspend,
            .resume
        ]
        var kinds = treatments.map {
            WatchLoanMessage.Kind
                .treatmentRequest(WatchLoanTreatmentRequest(requestID: F.requestA, issuedAt: F.now, treatment: $0))
        }
        kinds += [WatchLoanTreatmentOutcome.done, .refused(reason: "A bolus was given in the last few minutes."), .unconfirmed]
            .map { .treatmentResult(requestID: F.requestA, outcome: $0) }
        for kind in kinds {
            let envelope = WatchLoanEnvelope(
                protocolVersion: WatchLoanEnvelope.currentProtocolVersion,
                messageID: F.requestB,
                sentAt: F.now,
                message: F.message(4, kind)
            )
            #expect(WatchLoanWire.decode(try WatchLoanWire.encode(envelope)) == .message(envelope))
        }
    }

    @Test(
        "Bolus, suspend and resume are live-only and valid 30 s either way; adjustments 5 min; carbs always"
    ) func treatmentLifetime() {
        func request(_ treatment: WatchLoanTreatment) -> WatchLoanTreatmentRequest {
            WatchLoanTreatmentRequest(requestID: F.requestA, issuedAt: F.now, treatment: treatment)
        }
        for live in [WatchLoanTreatment.bolus(units: 1, carbs: 0), .suspend, .resume] {
            #expect(live.isLiveOnly)
            #expect(!request(live).isExpired(at: F.now.addingTimeInterval(30)))
            #expect(request(live).isExpired(at: F.now.addingTimeInterval(31)))
            #expect(request(live).isExpired(at: F.now.addingTimeInterval(-31)))
        }
        for queued in [WatchLoanTreatment.startAdjustment(.override, presetID: "p"), .cancelOverride, .cancelTempTarget] {
            #expect(!queued.isLiveOnly)
            #expect(!request(queued).isExpired(at: F.now.addingTimeInterval(300)))
            #expect(request(queued).isExpired(at: F.now.addingTimeInterval(301)))
        }
        #expect(!WatchLoanTreatment.carbs(grams: 20, at: F.now).isLiveOnly)
        #expect(!request(.carbs(grams: 20, at: F.now)).isExpired(at: F.now.addingTimeInterval(24 * 3600)))
        #expect(WatchLoanTreatment.cancelBolus(startedAt: F.now).isLiveOnly)
        #expect(!request(.cancelBolus(startedAt: F.now)).isExpired(at: F.now.addingTimeInterval(3600)), "names its bolus")
    }

    @Test("Below the phone's epoch a treatment result still gets through; a request never reaches the phone") func treatmentInbox() {
        let result = F.message(3, .treatmentResult(requestID: F.requestA, outcome: .done))
        #expect(WatchLoanInbox.passes(result, phoneEpoch: 5))
        let request = F.message(3, .treatmentRequest(WatchLoanTreatmentRequest(
            requestID: F.requestA,
            issuedAt: F.now,
            treatment: .cancelOverride
        )))
        #expect(!WatchLoanInbox.passes(request, phoneEpoch: 5))
    }

    @Test("Garbage is malformed") func malformed() {
        #expect(WatchLoanWire.decode(Data("nope".utf8)) == .malformed)
        #expect(WatchLoanWire.decode(Data(#"{"protocolVersion":1}"#.utf8)) == .malformed)
    }
}

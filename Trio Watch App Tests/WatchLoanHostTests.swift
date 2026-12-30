import Foundation
import G6SensorKit
import LoopKit
import MedtrumKit
import Testing
@testable import Trio

final class FakeTransport: WatchLoanTransport {
    var isReachable = true
    var sent: [[String: Any]] = []
    /// The phone's epoch in answer to a status query; nil stays silent.
    var phoneEpoch: Int64?

    func send(_ payload: [String: Any]) {
        sent.append(payload)
    }

    func sendLive(_ payload: [String: Any], reply: (([String: Any]) -> Void)?) -> Bool {
        guard isReachable else { return false }
        sent.append(payload)
        if let phoneEpoch { reply?([WatchLoanWireKey.phoneEpoch: NSNumber(value: phoneEpoch)]) }
        return true
    }

    var onAwaitQueuedTransfers: (() -> Void)?
    func awaitQueuedTransfers(upTo _: TimeInterval) async {
        onAwaitQueuedTransfers?()
    }

    var messages: [WatchLoanMessage] {
        sent.compactMap { $0[WatchLoanWireKey.message] as? Data }.compactMap {
            if case let .message(envelope) = WatchLoanWire.decode($0) { return envelope.message }
            return nil
        }
    }

    var stops: [WatchLoanStop] {
        sent.compactMap { $0[WatchLoanWireKey.message] as? Data }.compactMap {
            if case let .stop(stop) = WatchLoanWire.decode($0) { return stop }
            return nil
        }
    }

    var batches: [WatchLoanRecordBatch] {
        sent.compactMap { $0[WatchLoanWireKey.records] as? Data }.compactMap { try? WatchLoanRecordBatch.decode($0) }
    }
}

final class FakeNotifier: WatchLoanNotifier {
    var pending: [String: (title: String, date: Date?)] = [:]
    var posted: [String] = []
    var bodies: [String: String] = [:]

    func post(id: String, title: String, body: String, at date: Date?, timeSensitive _: Bool, category _: String?) {
        pending[id] = (title, date)
        posted.append(id)
        bodies[id] = body
    }

    func cancel(ids: [String]) {
        for id in ids { pending[id] = nil }
    }

    var notLooping: [Date] {
        pending.filter { $0.key.hasPrefix(WatchLoanAlerts.notLoopingPrefix) }.compactMap(\.value.date).sorted()
    }
}

@MainActor final class FakeCGM: LoanCGMSource {
    let needsPairing = false
    let isActive = true
    private(set) var rechecks = 0
    func adopt(export _: Data) async {}
    func restore() {}
    func recheckAcquisition() { rechecks += 1 }
    func retire() async {}
}

final class FakeActivity: LoanBackgroundActivity {
    var isExpired = false
    private(set) var ended = false
    func end() { ended = true }
}

/// Reads main-actor state from the kit's queues, as the double needs to.
func onMain<T>(_ read: @MainActor() -> T) -> T {
    if Thread.isMainThread { return MainActor.assumeIsolated(read) }
    return DispatchQueue.main.sync { MainActor.assumeIsolated(read) }
}

/// A loan world for the host: one pod, a pump double per manager the factory builds, a fake phone link.
@MainActor final class LoanFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("loan-\(UUID().uuidString)")
    let pod = PodModel()
    let transport = FakeTransport()
    let notifier = FakeNotifier()
    var foreground = false
    /// SMB always on in the grant's preferences. Off by default, so a cycle's SMB doesn't run into later steps.
    var smb = false
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var battery: Float = 1
    var model = "Watch7,1"
    var notificationsAllowed = true
    var sensorIsPaired = true
    var activity = FakeActivity()
    var requestTimeout = WatchLoan.watchRequestTimeout
    var handBackResend: TimeInterval = 60
    var adoptTimeout: TimeInterval = 60
    private(set) var logShipments = 0
    var tempTargetPresets: [WatchLoanSnapshot.TempTargetPreset] = []
    var overridePresets: [WatchLoanSnapshot.OverridePreset] = []
    /// The grant's glucose smoothing, with the phone's raw window and the UKF's learned state.
    var smootherState: UnscentedKalmanFilter.PersistedState?
    let cgm = FakeCGM()
    private(set) var adopted = 0
    private(set) var restored = 0
    private(set) var doubles: [LoanPumpDouble] = []
    var configure: (LoanPumpDouble) -> Void = { _ in }
    var host: WatchLoanHost!

    var files: WatchLoanFiles { WatchLoanFiles(directory: directory) }
    var pump: LoanPumpDouble? { host.pump as? LoanPumpDouble }

    init() {
        host = makeHost()
    }

    func makeHost() -> WatchLoanHost {
        let factory = LoanPumpFactory(
            adopt: { [weak self] _, _ in
                guard let self else { return nil }
                adopted += 1
                return newDouble()
            },
            restore: { [weak self] raw in
                guard let self else { return nil }
                restored += 1
                let double = newDouble()
                double.isControlReleased = raw["released"] as? Bool ?? false
                // the kit keeps its own session across a relaunch
                if !double.isControlReleased, case .watch = pod.holder { pod.holder = .watch(ObjectIdentifier(double)) }
                return double
            }
        )
        let created = WatchLoanHost(env: WatchLoanEnvironment(
            files: files,
            transport: transport,
            notifier: notifier,
            pumpFactory: factory,
            cgm: cgm,
            now: { [weak self] in self?.clock ?? Date() },
            isForeground: { [weak self] in self?.foreground ?? false },
            batteryLevel: { [weak self] in self?.battery },
            notificationsAllowed: { [weak self] in self?.notificationsAllowed ?? false },
            sensorIsPaired: { [weak self] in self?.sensorIsPaired ?? false },
            modelIdentifier: { [weak self] in self?.model },
            appBuild: "1",
            beginActivity: { [weak self] _ in self?.activity ?? FakeActivity() },
            adoptTimeout: adoptTimeout,
            requestTimeout: requestTimeout,
            handBackResendInterval: handBackResend,
            phoneAnswerTimeout: 0.2,
            phoneAnswerWindow: 1.5,
            grantPartsWait: 0.3,
            shipLogs: { [weak self] in self?.logShipments += 1 }
        ))
        return created
    }

    private func newDouble() -> LoanPumpDouble {
        let double = LoanPumpDouble(pod: pod)
        double.now = { [weak self] in onMain { self?.clock ?? Date() } }
        // End cancels the temp after `returning` is saved, before the release
        double.hostMayCommand = { [weak self] command in
            onMain {
                guard let state = self?.host?.state else { return false }
                if case .returning = state { return command.hasPrefix("temp 0.0 U/h 0 min") }
                return state.mayCommandPump
            }
        }
        configure(double)
        doubles.append(double)
        return double
    }

    func relaunch() async {
        host = makeHost()
        await host.relaunch()
    }

    var violations: [String] { doubles.flatMap(\.violations) }

    // MARK: Phone

    nonisolated static func orefInputs(now: Date, glucose: Int, count: Int = 36) throws -> OrefInputs {
        var preferences = Preferences()
        preferences.maxIOB = 6
        preferences.enableUAM = true
        return try OrefInputs(
            pumpSettings: JSONBridge.from(string: #"{"insulin_action_curve": 10, "maxBolus": 10, "maxBasal": 3}"#),
            bgTargets: JSONBridge.from(
                string: #"{"units": "mg/dL", "user_preferred_units": "mg/dL", "targets": [{"low": 100, "high": 100, "start": "00:00:00", "offset": 0}]}"#
            ),
            basalProfile: JSONBridge.from(string: #"[{"start": "00:00:00", "minutes": 0, "rate": 1.0}]"#),
            insulinSensitivities: JSONBridge.from(
                string: #"{"units": "mg/dL", "user_preferred_units": "mg/dL", "sensitivities": [{"sensitivity": 50, "offset": 0, "start": "00:00:00"}]}"#
            ),
            carbRatios: JSONBridge
                .from(string: #"{"units": "grams", "schedule": [{"start": "00:00:00", "offset": 0, "ratio": 10}]}"#),
            tempTargets: [],
            preferences: preferences,
            dosingMode: .closed,
            microBolusAllowed: true,
            activeTempTarget: nil,
            activeOverride: nil,
            tddHistory: [],
            hasSufficientTDD: false,
            glucose: readings(now: now, count: count, value: glucose),
            pumpHistory: [],
            carbs: [],
            currentTemp: TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: now),
            supportedBasalRates: (0 ... 60).map { Decimal($0) / 20 },
            autosens: nil,
            clock: now,
            timeZone: .current
        )
    }

    nonisolated static func readings(now: Date, count: Int, value: Int, newestAgo: TimeInterval = 120) -> [BloodGlucose] {
        (0 ..< count).map { index in
            OrefInputs.bloodGlucose(
                id: nil,
                date: now.addingTimeInterval(-newestAgo - Double(index * 300)),
                glucose: Int16(value),
                smoothedGlucose: nil,
                isManual: false,
                direction: "Flat",
                shouldSmoothGlucose: false,
                roundingBehavior: NSDecimalNumberHandler(
                    roundingMode: .plain, scale: 0, raiseOnExactness: false, raiseOnOverflow: false,
                    raiseOnUnderflow: false, raiseOnDivideByZero: false
                )
            )
        }
    }

    func snapshot(
        requestID: UUID,
        epoch: Int64,
        now: Date,
        glucose: Int,
        alarms: [GlucoseAlert],
        count: Int = 36,
        dosingMode: DosingMode = .closed
    ) throws -> WatchLoanSnapshot {
        let export = try PropertyListSerialization.data(
            fromPropertyList: SharedPluginConfiguration(managerIdentifier: "Double", asOf: now, state: ["pod": 1]).rawValue,
            format: .binary,
            options: 0
        )
        var oref = try Self.orefInputs(now: now, glucose: glucose, count: count)
        oref.dosingMode = dosingMode
        oref.preferences?.enableSMBAlways = smb
        var snapshot = WatchLoanSnapshot(
            versions: .init(schema: 1, protocolVersion: 1, appBuild: "1", pumpManager: "Double", cgmManager: "G7"),
            requestID: requestID,
            epoch: epoch,
            expiresAt: now.addingTimeInterval(30),
            phoneTime: now,
            timeZoneIdentifier: TimeZone.current.identifier,
            oref: oref,
            overrideAtGrant: nil,
            tempTargetAtGrant: nil,
            bolusCalculator: .init(
                units: .mgdL,
                fraction: 1,
                fattyMealFactor: 0.7,
                sweetMealFactor: 1,
                maxCarbs: 250,
                supportedBolusVolumes: [0.05]
            ),
            glucoseAlarms: alarms,
            glucoseAlarmConfiguration: GlucoseAlertConfiguration(),
            pumpExport: export,
            cgmExport: export,
            deliveryPulseUnits: 0.05,
            releaseReading: .init(units: 10, at: now)
        )
        snapshot.tempTargetPresets = tempTargetPresets
        snapshot.overridePresets = overridePresets
        if let smootherState {
            snapshot.smoothGlucose = true
            snapshot.smoothingWindow = oref.glucose.compactMap { reading in
                UUID(uuidString: reading.id).map { .init(id: $0, date: reading.dateString, glucose: Int16(reading.sgv ?? 0)) }
            }
            snapshot.smootherState = smootherState
        }
        return snapshot
    }

    func payload(_ message: WatchLoanMessage, snapshot: WatchLoanSnapshot? = nil) throws -> [String: Any] {
        let envelope = WatchLoanEnvelope(protocolVersion: 1, messageID: UUID(), sentAt: clock, message: message)
        var payload: [String: Any] = [WatchLoanWireKey.message: try WatchLoanWire.encode(envelope)]
        if let snapshot { payload[WatchLoanWireKey.snapshot] = try snapshot.encoded() }
        return payload
    }

    func partPayloads(_ message: WatchLoanMessage, snapshot data: Data, requestID: UUID, epoch: Int64) throws
        -> [[String: Any]]
    {
        let envelope = WatchLoanEnvelope(protocolVersion: 1, messageID: UUID(), sentAt: clock, message: message)
        let messageData = try WatchLoanWire.encode(envelope)
        let pieces = WatchLoanSnapshot.split(data, requestID: requestID, epoch: epoch)
        return try pieces.enumerated().map { offset, piece in
            var payload: [String: Any] = [
                WatchLoanWireKey.snapshotPartHeader: try JSONEncoder().encode(piece.header),
                WatchLoanWireKey.snapshotPart: piece.bytes
            ]
            if offset == pieces.count - 1 { payload[WatchLoanWireKey.message] = messageData }
            return payload
        }
    }

    /// Start, then the phone's grant for epoch 1: the watch holds the pump.
    func startLoan(
        glucose: Int = 160,
        alarms: [GlucoseAlert] = [],
        count: Int = 36,
        dosingMode: DosingMode = .closed
    ) async throws {
        await host.startTapped()
        guard case let .request(requestID) = transport.messages.last?.kind else {
            Issue.record("no request sent")
            return
        }
        pod.holder = .nobody // the phone released
        let now = clock
        let grant = WatchLoanMessage(epoch: 1, kind: .grant(requestID: requestID, expiresAt: now.addingTimeInterval(30)))
        await host.receive(try payload(
            grant,
            snapshot: snapshot(
                requestID: requestID,
                epoch: 1,
                now: now,
                glucose: glucose,
                alarms: alarms,
                count: count,
                dosingMode: dosingMode
            )
        ))
    }

    /// A treatment the phone asks for in the loan of `epoch`, issued now unless `issuedAt` says otherwise.
    func phoneRequest(_ treatment: WatchLoanTreatment, epoch: Int64 = 1, issuedAt: Date? = nil) throws -> [String: Any] {
        let request = WatchLoanTreatmentRequest(requestID: UUID(), issuedAt: issuedAt ?? clock, treatment: treatment)
        return try payload(WatchLoanMessage(epoch: epoch, kind: .treatmentRequest(request)))
    }

    var phoneResults: [WatchLoanTreatmentOutcome] {
        transport.messages.compactMap {
            if case let .treatmentResult(_, outcome) = $0.kind { return outcome }
            return nil
        }
    }

    /// Five minutes later, a reading 10 s old.
    func reading(_ value: Int, after minutes: Double = 5) async {
        clock = clock.addingTimeInterval(minutes * 60)
        await host.receiveReadings(Self.readings(now: clock, count: 1, value: value, newestAgo: 10))
    }

    /// The phone stored every batch sent so far.
    func acknowledgeBatches() async throws {
        for batch in transport.batches {
            let ack = try JSONEncoder().encode(WatchLoanRecordAck(epoch: batch.epoch, batchID: batch.batchID))
            await host.receive([WatchLoanWireKey.recordsAck: ack])
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("Watch loan host", .serialized) @MainActor struct WatchLoanHostTests {
    @Test("The kits' state is saved off the main thread, also when they report from it") func kitStateSavedOffMain() async throws {
        let fixture = LoanFixture()
        let files = fixture.files
        let delegate: PumpManagerDelegate = WatchLoanPumpDelegate(
            files: files,
            records: WatchLoanRecordStore(files: files),
            now: Date.init
        )
        let medtrum = try #require(MedtrumPumpManager(rawState: [:]))
        medtrum.pumpManagerDelegate = delegate
        medtrum.stopSupersedingAnotherController()
        for _ in 0 ..< 50 where !FileManager.default.fileExists(atPath: files.url(.pumpState).path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: files.url(.pumpState).path))

        let sensor = G6CGMManager(state: G6CGMManagerState(transmitterID: "8TEST1", isOnboarded: true))
        let cgm: CGMManagerDelegate = WatchLoanCGM(files: files)
        await cgm.cgmManagerDidUpdateState(sensor)
        #expect(FileManager.default.fileExists(atPath: files.url(.cgmState).path))
    }

    @Test("Every alert of a loan shows and sounds while Trio is open on the watch") func alertsInForeground() async throws {
        let notifier = FakeNotifier()
        let alerts = WatchLoanAlerts(notifier: notifier)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        alerts.armNotLooping(after: now, now: now)
        for alert in [
            LoanAlert.phoneDidNotAnswer, .startRefused(.busy), .endRefused(.releaseRefused),
            .stopped(.superseded), .stopped(.foreignSession), .podUnreachable
        ] {
            alerts.post(alert)
        }
        alerts.apply([.fire(GlucoseAlert(type: .urgentLow), valueMgDL: 50)], units: .mgdL)
        alerts.postBluetoothBudget()
        _ = alerts.postBattery(level: 0.05, previousNotice: 0)
        alerts.postPodUnreachable(phoneReachable: false)
        alerts.postNotSaved()
        alerts.postRestartWatch()
        alerts.postBookedIntent()
        #expect(notifier.posted.count > 15)
        for id in notifier.posted {
            #expect(WatchNotificationHandler.presentation(for: id) == [.banner, .list, .sound], "\(id)")
        }
    }

    @Test("Other notifications stay quiet while Trio is open on the watch") func otherNotificationsInForeground() {
        #expect(WatchNotificationHandler.presentation(for: WatchAlarms.notificationPrefix + "low") == [.banner, .list, .sound])
        #expect(WatchNotificationHandler.presentation(for: "something.else").isEmpty)
    }

    @Test("Start, adopt, loop on readings with a pump double that never sees a command while not owner") func simulatorLoop() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        #expect(world.host.state == .holding(epoch: 1))
        #expect(world.adopted == 1)
        #expect(world.pump?.takeControlCalls == 1)
        #expect(world.pump?.heartbeatRequests == [nil] && world.pump?.mustProvideHeartbeat == [false])
        #expect(world.transport.messages.last?.kind == .holding)
        #expect(world.notifier.notLooping.count == 10)
        #expect(world.host.awaitingFirstReading && !world.host.isInControl)

        await world.reading(160)
        #expect(!world.host.awaitingFirstReading && world.host.isInControl)
        let commands = try #require(world.pump?.commands)
        #expect(commands.contains { $0.hasPrefix("temp") })
        #expect(!commands.contains { $0.contains("SMB") }, "SMB off in the preferences")
        #expect(world.host.intents.isEmpty)
        #expect(world.host.loop.lastConfirmedCycleAt != nil)
        #expect(world.transport.batches.last?.epoch == 1)
        #expect(world.activity.ended)

        // the phone takes the pump back: the revoke stops the watch, and nothing reaches the pod afterwards
        await world.host.receive([WatchLoanWireKey.message: try WatchLoanWire.encode(WatchLoanStop(kind: .revoke, epoch: 2))])
        #expect(world.host.state == .stopped(epoch: 1, reason: .superseded))
        #expect(world.pump?.isControlReleased == true)
        #expect(world.transport.stops.contains { $0.kind == .stop && $0.epoch == 1 && $0.released })
        let count = world.pump?.commands.count
        await world.reading(150)
        #expect(world.pump?.commands.count == count)
        #expect(world.violations.isEmpty, "\(world.violations)")
    }

    @Test("Micro boluses in the foreground and in background wakes", arguments: [
        true,
        false
    ]) func microBolus(foreground: Bool) async throws {
        let world = LoanFixture()
        world.smb = true
        world.foreground = foreground
        try await world.startLoan(glucose: 180)
        await world.reading(185)
        let commands = try #require(world.pump?.commands)
        #expect(commands.contains { $0.contains("SMB") }, "\(commands)")
        #expect(world.violations.isEmpty)
    }

    @Test("A temp basal the pump didn't confirm keeps the SMB planned with it from going out") func noSMBAfterFailedTemp() async throws {
        let world = LoanFixture()
        world.smb = true
        try await world.startLoan(glucose: 180)
        world.pump?.commandError = .communication(nil)
        await world.reading(185)
        let commands = try #require(world.pump?.commands)
        #expect(commands.contains { $0.hasPrefix("temp") }, "\(commands)")
        #expect(!commands.contains { $0.contains("SMB") }, "\(commands)")
        #expect(world.host.cycleInfo.lastResult?.contains("SMB not sent") == true)
        #expect(world.host.loop.lastConfirmedCycleAt == nil)

        // the pump answers again: temp basal and SMB go out as planned
        world.pump?.commandError = nil
        await world.reading(190)
        #expect(world.pump?.commands.contains { $0.contains("SMB") } == true)
        #expect(world.violations.isEmpty)
    }

    private func splitGrant(_ world: LoanFixture) async throws
        -> (grant: WatchLoanMessage, payloads: [[String: Any]], snapshot: WatchLoanSnapshot)?
    {
        await world.host.startTapped()
        guard case let .request(requestID) = world.transport.messages.last?.kind else {
            Issue.record("no request sent")
            return nil
        }
        world.pod.holder = .nobody
        let now = world.clock
        var snapshot = try world.snapshot(requestID: requestID, epoch: 1, now: now, glucose: 160, alarms: [])
        // random ids don't compress, so the snapshot needs more than one piece
        snapshot.smoothingWindow = (0 ..< 5000).map { index in
            WatchLoanSnapshot.RawReading(id: UUID(), date: now.addingTimeInterval(-Double(index) * 17), glucose: 100)
        }
        let data = try snapshot.encoded()
        #expect(data.count > WatchLoanSnapshot.partBytes)
        let grant = WatchLoanMessage(epoch: 1, kind: .grant(requestID: requestID, expiresAt: now.addingTimeInterval(30)))
        let payloads = try world.partPayloads(grant, snapshot: data, requestID: requestID, epoch: 1)
        #expect(payloads.count >= 2)
        return (grant, payloads, snapshot)
    }

    @Test("Each loop's TDD row goes to the phone until it is acknowledged") func tddRowsToPhone() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.reading(160)
        let first = try #require(world.transport.batches.last)
        let firstRows = try #require(first.tddRows)
        #expect(firstRows.count == 1 && firstRows[0].date != nil && firstRows[0].total != nil)

        let ack = try JSONEncoder().encode(WatchLoanRecordAck(epoch: first.epoch, batchID: first.batchID))
        await world.host.receive([WatchLoanWireKey.recordsAck: ack])
        await world.reading(150)
        let next = try #require(world.transport.batches.last?.tddRows)
        #expect(next.count == 1)
        #expect(next.first?.date != firstRows.first?.date)
    }

    @Test("A long loan's records go in batches WatchConnectivity takes, each acknowledged on its own") func recordBatches() async throws {
        let world = LoanFixture()
        let files = world.files
        try await WatchLoanFiles.io { try Self.checkRecordBatches(files) }
        withExtendedLifetime(world) {}
    }

    private nonisolated static func checkRecordBatches(_ files: WatchLoanFiles) throws {
        let now = Date()
        let store = WatchLoanRecordStore(files: files)
        try store.reset(epoch: 1, pulseUnits: 0.05)
        try store.storeGlucose(LoanFixture.readings(now: now, count: 120, value: 140), newestKnown: nil)
        try store.storePumpEvents((0 ..< 60).map { index in
            let date = now.addingTimeInterval(Double(-index) * 600)
            let dose = DoseEntry(
                type: .bolus, startDate: date, endDate: date, value: 0.35, unit: .units,
                doseId: UUID(), deliveredUnits: 0.35, automatic: true
            )
            return NewPumpEvent(date: date, dose: dose, raw: Data("event \(index)".utf8), title: "Bolus")
        }, replacePendingEvents: false, at: now)

        let batches = try store.nextBatches(epoch: 1, now: now, resend: .none)
        #expect(batches.count == 4)
        #expect(batches.reduce(0) { $0 + $1.glucose.count } == 120 && batches.reduce(0) { $0 + $1.pumpEvents.count } == 60)
        #expect(Set(batches.flatMap { $0.glucose.map(\.id) }).count == 120)
        for batch in batches { #expect(try batch.encoded().count < 40000, "room for the loop status in 64 KB") }
        let oldest = batches.map { ($0.glucose.map(\.dateString) + $0.pumpEvents.map(\.date)).min() ?? .distantFuture }
        #expect(oldest == oldest.sorted(), "the oldest go first")

        // sent once: only the status goes until the phone had time to answer
        let quiet = try store.nextBatches(epoch: 1, now: now, resend: .stale)
        #expect(quiet.count == 1 && quiet[0].glucose.isEmpty && quiet[0].pumpEvents.isEmpty)

        // any batch's acknowledgement counts, in any order, also after a relaunch
        try store.acknowledge(WatchLoanRecordAck(epoch: 1, batchID: batches[3].batchID), now: now)
        try store.acknowledge(WatchLoanRecordAck(epoch: 1, batchID: batches[1].batchID), now: now)
        let relaunched = WatchLoanRecordStore(files: files)
        relaunched.load()
        #expect(relaunched.hasStaleBatch(at: now.addingTimeInterval(299)) == false)
        let later = now.addingTimeInterval(300)
        #expect(relaunched.hasStaleBatch(at: later))
        #expect(try relaunched.nextBatches(epoch: 1, now: later, resend: .none).count == 1, "nothing more piles up in the queue")
        let again = try relaunched.nextBatches(epoch: 1, now: later, resend: .stale)
        #expect(again.dropLast().map(\.batchID) == [batches[0].batchID, batches[2].batchID], "with the same IDs")
        #expect(again[0].glucose.map(\.id) == batches[0].glucose.map(\.id))
        #expect(again[0].pumpEvents == batches[0].pumpEvents)

        for id in [batches[0].batchID, batches[2].batchID] {
            try relaunched.acknowledge(WatchLoanRecordAck(epoch: 1, batchID: id), now: later)
        }
        let last = try relaunched.nextBatches(epoch: 1, now: later, resend: .all)
        #expect(last.count == 1 && last[0].glucose.isEmpty && last[0].pumpEvents.isEmpty)
    }

    @Test("Records saved by an earlier build load and go again") func recordsFromEarlierBuild() async throws {
        let world = LoanFixture()
        let files = world.files
        let batches = try await WatchLoanFiles.io {
            var saved = WatchLoanRecordStore.Contents(epoch: 3)
            saved.glucose = LoanFixture.readings(now: Date(), count: 2, value: 140)
            try files.save(saved, to: .records)
            let store = WatchLoanRecordStore(files: files)
            store.load()
            #expect(store.snapshot.epoch == 3 && store.snapshot.pending == nil)
            return try store.nextBatches(epoch: 3, now: Date(), resend: .none)
        }
        #expect(batches.first?.glucose.count == 2)
        withExtendedLifetime(world) {}
    }

    @Test("A stop sends again all the phone hasn't acknowledged, before the stop itself") func stopSendsEverything() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        world.transport.isReachable = false
        await world.reading(160)
        await world.reading(150)
        let queued = world.transport.batches
        #expect(
            queued.contains { $0.glucose.contains { $0.sgv == 160 } } && queued
                .contains { $0.glucose.contains { $0.sgv == 150 } }
        )

        world.transport.isReachable = true
        let before = world.transport.sent.count
        await world.host.receive([WatchLoanWireKey.message: try WatchLoanWire.encode(WatchLoanStop(kind: .revoke, epoch: 2))])
        let sent = Array(world.transport.sent.dropFirst(before))
        let stopAt = try #require(sent.firstIndex { $0[WatchLoanWireKey.message] != nil })
        let batches = sent[..<stopAt].compactMap { $0[WatchLoanWireKey.records] as? Data }
            .compactMap { try? WatchLoanRecordBatch.decode($0) }
        let values = Set(batches.flatMap { $0.glucose.compactMap(\.sgv) })
        #expect(values.isSuperset(of: [150, 160]), "\(values)")
        #expect(Set(queued.filter { !$0.glucose.isEmpty }.map(\.batchID)).isSubset(of: Set(batches.map(\.batchID))))
    }

    @Test("After the loan, unacknowledged records go again when the phone is in reach, until it has them") func resendsAfterLoan(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.reading(160)
        await world.host.receive([WatchLoanWireKey.message: try WatchLoanWire.encode(WatchLoanStop(kind: .revoke, epoch: 2))])
        await world.host.stopAcknowledged()
        #expect(world.host.state == .idle(epoch: 1))

        var count = world.transport.batches.count
        await world.host.phoneBecameReachable()
        #expect(world.transport.batches.count == count, "just sent")
        world.clock = world.clock.addingTimeInterval(300)
        await world.host.phoneBecameReachable()
        #expect(world.transport.batches.dropFirst(count).contains { $0.glucose.contains { $0.sgv == 160 } })

        try await world.acknowledgeBatches()
        world.clock = world.clock.addingTimeInterval(300)
        count = world.transport.batches.count
        await world.host.phoneBecameReachable()
        #expect(world.transport.batches.count == count, "the phone has everything")
    }

    @Test("The phone's drag-to-watch Start: the watch's own checks, then its request") func startAskedByPhone() async throws {
        let world = LoanFixture()
        world.battery = 0.1
        #expect(await world.host.startAskedByPhone() == .watchBatteryLow)
        guard case .idle = world.host.state else {
            Issue.record("not idle")
            return
        }
        #expect(world.transport.messages.isEmpty)

        world.battery = 1
        #expect(await world.host.startAskedByPhone() == nil)
        guard case .requesting = world.host.state else {
            Issue.record("not requesting")
            return
        }
        guard case .request = world.transport.messages.last?.kind else {
            Issue.record("no request sent")
            return
        }
        #expect(await world.host.startAskedByPhone() == .busy)
    }

    @Test("The log goes to the phone when watch mode ends, by End or a stop, and not before") func logsAfterLoan() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.reading(160)
        await world.host.endTapped()
        #expect(world.host.state == .returning(epoch: 1))
        #expect(world.logShipments == 0)
        await world.host.receive(try world.payload(WatchLoanMessage(epoch: 1, kind: .handBackAck)))
        #expect(world.host.state == .idle(epoch: 1))
        #expect(world.logShipments == 1)

        #expect(WatchLoanHost.loanEnds(from: .holding(epoch: 1), to: .returning(epoch: 1)) == false)
        #expect(WatchLoanHost.loanEnds(from: .returning(epoch: 1), to: .idle(epoch: 1)))
        #expect(WatchLoanHost.loanEnds(from: .holding(epoch: 1), to: .stopped(epoch: 1, reason: .foreignSession)))
        #expect(WatchLoanHost.loanEnds(from: .idle(epoch: 1), to: .idle(epoch: 2)) == false)
        #expect(WatchLoanHost.loanEnds(from: .requesting(epoch: 1, requestID: UUID()), to: .idle(epoch: 1)) == false)
    }

    @Test(
        "Start doesn't show the watch in control before its first reading, also while the adopt runs"
    ) func startNotInControlEarly(
    ) async throws {
        let world = LoanFixture()
        var phaseDuringAdopt: TrioOnWatchStatus.Phase?
        world.configure = { _ in phaseDuringAdopt = world.host.uiStatus().phase }
        try await world.startLoan()
        #expect(phaseDuringAdopt == .waitingForReading)
        #expect(world.host.uiStatus().phase == .waitingForReading && world.host.uiStatus().pumpAdopted)
        await world.reading(160)
        #expect(world.host.uiStatus().phase == .inControl)
    }

    @Test("A grant in pieces is adopted once every piece arrived, also when the grant comes first") func grantInParts(
    ) async throws {
        for grantFirst in [false, true] {
            let world = LoanFixture()
            let (_, payloads, _) = try #require(try await splitGrant(world))
            if grantFirst {
                let last = try #require(payloads.last)
                let grantDone = Task { @MainActor in await world.host.receive(last) }
                try await Task.sleep(nanoseconds: 50_000_000)
                for payload in payloads.dropLast() { await world.host.receive(payload) }
                _ = await grantDone.value
            } else {
                for payload in payloads { await world.host.receive(payload) }
            }
            #expect(world.host.state == .holding(epoch: 1), "grant first: \(grantFirst)")
            #expect(world.adopted == 1)
            #expect(world.host.snapshot?.smoothingWindow.count == 5000)
        }
    }

    @Test("A copy of a grant that gives up waiting for its pieces leaves the adopted snapshot alone") func lateGrantCopy(
    ) async throws {
        let world = LoanFixture()
        let (grant, payloads, snapshot) = try #require(try await splitGrant(world))
        // the first copy's grant arrives without its other pieces and waits for them
        let first = try #require(payloads.last)
        let firstDone = Task { @MainActor in await world.host.receive(first) }
        try await Task.sleep(nanoseconds: 50_000_000)
        // the resent copy arrives whole and is adopted while the first still waits
        await world.host.receive(try world.payload(grant, snapshot: snapshot))
        #expect(world.host.state == .holding(epoch: 1))
        _ = await firstDone.value
        #expect(world.host.state == .holding(epoch: 1))
        #expect(world.host.snapshot?.smoothingWindow.count == 5000)
    }

    @Test(
        "A grant missing a piece, or with a corrupted one, is rejected as incomplete; nothing is adopted"
    ) func grantInPartsIncomplete() async throws {
        for corrupt in [false, true] {
            let world = LoanFixture()
            let (_, payloads, _) = try #require(try await splitGrant(world))
            if corrupt {
                var first = payloads[0]
                var bytes = try #require(first[WatchLoanWireKey.snapshotPart] as? Data)
                bytes[bytes.startIndex] ^= 0xFF
                first[WatchLoanWireKey.snapshotPart] = bytes
                await world.host.receive(first)
                for payload in payloads.dropFirst() { await world.host.receive(payload) }
            } else {
                for payload in payloads.dropFirst() { await world.host.receive(payload) }
            }
            #expect(world.host.state == .idle(epoch: 0), "corrupt: \(corrupt)")
            #expect(world.adopted == 0)
            guard case let .grantRejected(_, reason) = world.transport.messages.last?.kind else {
                Issue.record("no rejection sent, corrupt: \(corrupt)")
                continue
            }
            #expect(reason == .snapshotIncomplete)
        }
    }

    @Test("A new loan doesn't show the previous loan's last loop or values") func newLoanStartsBlank() async throws {
        let world = LoanFixture()
        world.host.loop.lastConfirmedCycleAt = world.clock.addingTimeInterval(-3 * 3600)
        world.host.loop.lastCycleAt = world.clock.addingTimeInterval(-3 * 3600)
        world.host.loop.iob = 2
        try await world.startLoan()
        #expect(world.host.loop == WatchLoanHost.LoopStatus())
        #expect(world.host.uiStatus().lastLoopAt == nil)
    }

    @Test("A pump that answered and then dropped its idle link is not reported unreachable") func idleLinkAfterAnswer() async throws {
        for answered in [true, false] {
            let world = LoanFixture()
            world.adoptTimeout = 0.2
            world.host = world.makeHost()
            try await world.startLoan()
            let pump = try #require(world.pump)
            if answered { world.host.pumpControlBecameReady(pump) }
            pump.linkUp = false
            try await Task.sleep(nanoseconds: 500_000_000)
            #expect((world.host.lastAlert == .podUnreachable) == !answered, "answered: \(answered)")
        }
    }

    @Test("A grant that isn't Closed Loop is rejected: no adopt, nothing reaches the pump") func grantNotClosedLoop() async throws {
        for mode in [DosingMode.open, .lowGlucoseSuspend, .basalTesting] {
            let world = LoanFixture()
            try await world.startLoan(dosingMode: mode)
            #expect(world.host.state == .idle(epoch: 0), "\(mode)")
            #expect(world.adopted == 0)
            guard case let .grantRejected(_, reason) = world.transport.messages.last?.kind else {
                Issue.record("no rejection sent for \(mode)")
                continue
            }
            #expect(reason == .notClosedLoop)
            await world.reading(180)
            #expect(world.doubles.allSatisfy { $0.commands.isEmpty }, "\(mode)")
            #expect(world.violations.isEmpty)
        }
    }

    @Test("A refused adopt is a foreign pod session: stopped, released, never a failed take") func refusedAdopt() async throws {
        let world = LoanFixture()
        await world.host.startTapped()
        guard case let .request(requestID) = world.transport.messages.last?.kind else {
            Issue.record("no request")
            return
        }
        // the phone took the pod back before the watch's adopt reached it
        world.pod.holder = .phone
        world.pod.phoneTookOver = true
        let now = world.clock
        let grant = WatchLoanMessage(epoch: 1, kind: .grant(requestID: requestID, expiresAt: now.addingTimeInterval(30)))
        await world.host.receive(try world.payload(grant, snapshot: world.snapshot(
            requestID: requestID,
            epoch: 1,
            now: now,
            glucose: 120,
            alarms: []
        )))
        try await Task.sleep(nanoseconds: 300_000_000)
        await world.host.serially {}
        #expect(world.host.state == .stopped(epoch: 1, reason: .foreignSession))
        #expect(world.pump?.releaseCalls == 1)
        #expect(world.transport.stops.contains { $0.kind == .stop && $0.epoch == 1 })
        #expect(world.notifier.notLooping.count == 10, "a stopped watch keeps its not-looping series")
        #expect(world.violations.isEmpty)
    }

    @Test("Relaunch while the kit holds the pod: no take, no adopt (W26)") func relaunchKitHolds() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.reading(160)
        // the phone is out of reach: a kit that holds the pod resumes without asking it
        world.transport.phoneEpoch = nil
        await world.relaunch()
        #expect(world.host.state == .holding(epoch: 1))
        #expect(world.restored == 1 && world.adopted == 1)
        #expect(world.pump?.takeControlCalls == 0)
        #expect(world.doubles.allSatisfy { $0.heartbeatRequests.allSatisfy { $0 == nil } }, "the pump heartbeat stays off")
        await world.reading(150)
        #expect(world.pump?.commands.isEmpty == false)
        #expect(world.violations.isEmpty)
    }

    @Test(
        "A held loan whose snapshot isn't Closed Loop: Open Loop sends nothing, the others never add insulin"
    ) func cycleDosingMode() async throws {
        for mode in [DosingMode.open, .lowGlucoseSuspend, .basalTesting] {
            let world = LoanFixture()
            world.smb = true
            world.foreground = true
            try await world.startLoan(glucose: 180)
            // the grant refuses these modes, so the saved snapshot is the only way in
            var saved = try #require(world.host.snapshot)
            saved.oref.dosingMode = mode
            let data = try saved.encoded()
            let files = world.files
            try await WatchLoanFiles.io { try files.write(data, to: .snapshot) }
            world.transport.phoneEpoch = nil
            await world.relaunch()
            #expect(world.host.state == .holding(epoch: 1))
            await world.reading(185)
            await world.reading(190)
            let commands = world.pump?.commands ?? []
            if mode == .open {
                #expect(commands.isEmpty, "\(commands)")
            } else {
                #expect(!commands.contains { $0.hasPrefix("bolus") }, "\(mode): \(commands)")
                let rates = commands.filter { $0.hasPrefix("temp") }
                    .compactMap { Decimal(string: String($0.dropFirst(5).prefix { $0 != " " })) }
                #expect(rates.allSatisfy { $0 <= 1 }, "\(mode): \(commands)")
            }
            #expect(world.violations.isEmpty)
        }
    }

    @Test("Relaunch before the adopt: adopt only when the phone confirms the epoch (W36, W37)") func relaunchBeforeAdopt() async throws {
        for phoneEpoch in [Int64(1), nil] {
            let world = LoanFixture()
            try await world.startLoan()
            // a crash right after `holding` was saved: the kit's state never reached disk
            try FileManager.default.removeItem(at: world.files.url(.pumpState))
            world.pod.holder = .nobody
            world.transport.phoneEpoch = phoneEpoch
            await world.relaunch()
            if phoneEpoch == 1 {
                #expect(world.host.state == .holding(epoch: 1))
                #expect(world.adopted == 2)
            } else {
                #expect(world.host.state == .stopped(epoch: 1, reason: .unconfirmed))
                #expect(world.adopted == 1)
                #expect(world.doubles.last?.takeControlCalls == 1, "no take after the relaunch")
            }
            #expect(world.violations.isEmpty)
        }
    }

    @Test("Relaunch when the phone is ahead stops the watch (W27)") func relaunchSuperseded() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        world.transport.phoneEpoch = 3
        await world.relaunch()
        #expect(world.host.state == .stopped(epoch: 1, reason: .superseded))
        #expect(world.pump?.takeControlCalls == 0)
        #expect(world.pump?.isControlReleased == true)
    }

    @Test("The phone took the pod while the watch slept: its next cycle sends nothing and stops") func foreignSessionInCycle() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.reading(160)
        let before = world.pump?.commands.count
        world.pod.holder = .phone
        await world.reading(150)
        try await Task.sleep(nanoseconds: 200_000_000)
        await world.host.serially {}
        #expect(world.host.state == .stopped(epoch: 1, reason: .foreignSession))
        #expect(world.pump?.commands.count == before)
        #expect(world.violations.isEmpty)
    }

    @Test("Cycle guards: stale pump status or too few readings enact nothing and don't move the series") func cycleGuards() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        let series = world.notifier.notLooping
        world.pump?.statusIsFresh = false
        world.pump?.lastSync = Date().addingTimeInterval(-600)
        await world.reading(160)
        #expect(world.pump?.commands.isEmpty == true)
        #expect(world.notifier.notLooping == series)

        world.pump?.statusIsFresh = true
        world.pump?.basalDeliveryState = .suspended(Date())
        await world.reading(160)
        #expect(world.pump?.commands.isEmpty == true, "nothing while the pump is suspended")
    }

    @Test(
        "A reachable phone gets a batch after a cycle that stopped early, a watch bolus and a suspend; an unreachable one doesn't"
    ) func sendsWhenReachable() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        let pump = try #require(world.pump)

        pump.statusIsFresh = false
        pump.lastSync = Date().addingTimeInterval(-600)
        try await world.acknowledgeBatches()
        var count = world.transport.batches.count
        await world.reading(130)
        #expect(world.transport.batches.count == count + 1, "the reading goes although the cycle stopped")
        #expect(world.transport.batches.last?.glucose.contains { $0.sgv == 130 } == true)

        world.transport.isReachable = false
        count = world.transport.batches.count
        await world.reading(140)
        #expect(world.transport.batches.count == count, "nothing queued for an unreachable phone")

        world.transport.isReachable = true
        pump.statusIsFresh = true
        try await world.acknowledgeBatches()
        count = world.transport.batches.count
        await world.host.requestBolus(units: 0.5, carbs: 10)
        #expect(world.host.bolus == .done)
        #expect(world.transport.batches.count == count + 2, "at the bolus's start and end")
        #expect(world.transport.batches.dropFirst(count).filter { $0.carbs.contains { $0.carbs == 10 } }.count == 1, "sent once")

        count = world.transport.batches.count
        await world.host.suspendInsulin()
        #expect(world.transport.batches.count == count + 1)
    }

    @Test("Too few readings in the last hour enact nothing") func glucoseGuard() async throws {
        let world = LoanFixture()
        try await world.startLoan(count: 1)
        await world.reading(160)
        #expect(world.pump?.commands.isEmpty == true, "two readings in the last hour")
        await world.reading(160)
        #expect(world.pump?.commands.isEmpty == false, "three readings in the last hour")
    }

    @Test("A failed intent write sends no command and alerts") func intentWriteFails() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        try FileManager.default.createDirectory(at: world.files.url(.intent), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: world.files.url(.intent).appendingPathComponent("blocker"),
            withIntermediateDirectories: true
        )
        await world.reading(160)
        #expect(world.pump?.commands.isEmpty == true)
        #expect(world.notifier.posted.contains("trio.loan.notSaved"))
    }

    @Test("An expired wake starts no command and leaves no intent") func expiredWake() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        world.activity.isExpired = true
        await world.reading(160)
        #expect(world.pump?.commands.isEmpty == true)
        #expect(world.host.intents.isEmpty)
        #expect(try world.files.read(.intent) == nil)
    }

    @Test(
        "An unconfirmed bolus is never retried, holds insulin back, and is booked as delivered once settled"
    ) func unresolvedIntent() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        world.pump?.commandError = .communication(nil)
        world.pump?.makesDeliveryUncertainOnError = true
        await world.host.requestBolus(units: 1)
        #expect(world.host.bolus == .uncertain)
        let intent = try #require(world.host.intents.first)
        #expect(try world.files.load([WatchDoseIntent].self, from: .intent) == [intent])

        // still uncertain: no command that adds insulin
        let before = world.pump?.commands.count ?? 0
        await world.reading(220)
        let after = Array(world.pump?.commands.dropFirst(before) ?? [])
        #expect(!after.contains { $0.hasPrefix("bolus") })

        // the kit settles without a record of the dose: booked as delivered, counted as booked in the next batch
        world.pump?.deliveryIsUncertain = false
        world.pump?.commandError = nil
        world.pod.delivered += 1
        await world.host.runCycle(trigger: .user)
        #expect(world.host.intents.isEmpty)
        let booked = world.host.records.snapshot.pumpEvents.values.filter(\.bookedIntent)
        #expect(booked.count == 1 && booked.first?.record.dose.deliveredUnits == 1)
        #expect(world.notifier.posted.contains("trio.loan.bookedIntent"))
        #expect(world.transport.batches.last?.pumpEvents.contains { $0.raw == booked.first?.record.raw } == true)
        #expect(world.violations.isEmpty)
    }

    @Test("A cycle keeps its background time until queued transfers have left") func cycleHoldsForQueuedTransfers() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        world.activity = FakeActivity()
        var endedAtWait: Bool?
        world.transport.onAwaitQueuedTransfers = { endedAtWait = world.activity.ended }
        await world.reading(160)
        #expect(endedAtWait == false)
        #expect(world.activity.ended)
    }

    @Test("Each command adds its own intent: a pending bolus survives a reduction, a suspend and a relaunch") func intentList(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 100)
        await world.reading(100)
        world.pump?.commandError = .communication(nil)
        world.pump?.makesDeliveryUncertainOnError = true
        await world.host.requestBolus(units: 1)
        #expect(world.host.intents.count == 1)

        // falling glucose: the reduction still goes out, and adds its own intent when it isn't confirmed either
        await world.reading(70)
        await world.reading(55)
        #expect(world.pump?.commands.contains { $0.hasPrefix("temp 0.0") } == true)
        await world.host.suspendInsulin()
        let kinds = world.host.intents.map(\.kind)
        #expect(kinds.first == .bolus(units: 1, automatic: false))
        #expect(kinds.contains(.suspend) && kinds.contains { if case .tempBasal = $0 { true } else { false } })
        #expect(try world.files.load([WatchDoseIntent].self, from: .intent)?.count == kinds.count)

        // a relaunch keeps all of them; once the kit is certain the bolus is booked and the reductions settle
        world.transport.phoneEpoch = 1
        await world.relaunch()
        #expect(world.host.intents.map(\.kind) == kinds)
        world.pump?.deliveryIsUncertain = false
        world.pump?.commandError = nil
        world.pod.delivered += 1
        await world.host.runCycle(trigger: .user)
        #expect(world.host.intents.isEmpty)
        let booked = world.host.records.snapshot.pumpEvents.values.filter(\.bookedIntent)
        #expect(booked.map(\.record.dose.type) == [.bolus])
        #expect(world.violations.isEmpty)
    }

    @Test("A recovered bolus is booked once, whether the kit's record comes before or after the booking", arguments: [
        true,
        false
    ]) func recoveredBolus(kitFirst: Bool) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        world.pump?.commandError = .communication(nil)
        world.pump?.makesDeliveryUncertainOnError = true
        await world.host.requestBolus(units: 1)
        let intent = try #require(world.host.intents.first)
        world.pump?.commandError = nil
        let dose = DoseEntry(
            type: .bolus,
            startDate: intent.createdAt.addingTimeInterval(2),
            endDate: intent.createdAt.addingTimeInterval(42),
            value: 1,
            unit: .units,
            doseId: nil,
            deliveredUnits: 1,
            automatic: false
        )
        world.pod.delivered += 1
        if kitFirst {
            // the kit recovers the dose at the status read and reports it on its queue, after the read returns
            world.pump?.recoverOnStatus = dose
            await world.host.runCycle(trigger: .user)
        } else {
            world.pump?.deliveryIsUncertain = false
            await world.host.runCycle(trigger: .user)
            #expect(world.host.records.snapshot.pumpEvents.values.contains { $0.bookedIntent })
            world.pump?.reportLater(dose)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(world.host.intents.isEmpty)
        let boluses = world.host.records.snapshot.pumpEvents.values.filter { $0.record.dose.type == .bolus }
        #expect(boluses.count == 1, "\(boluses.map(\.record.dose.programmedUnits))")
        #expect(boluses.first?.bookedIntent == false)
    }

    @Test("Resume goes out while a bolus is unconfirmed; another bolus doesn't") func resumeWhilePending() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        world.pump?.commandError = .communication(nil)
        world.pump?.makesDeliveryUncertainOnError = true
        await world.host.requestBolus(units: 1)
        #expect(world.host.intents.count == 1)
        world.pump?.commandError = nil
        await world.host.suspendInsulin()
        await world.host.resumeInsulin()
        let commands = world.pump?.commands ?? []
        #expect((commands.lastIndex(of: "suspend") ?? .max) < (commands.lastIndex(of: "resume") ?? -1))
        #expect(world.host.intents.count == 1, "the bolus intent stays; suspend and resume settled")
        let outcome = await world.host.command(.bolus(units: 0.5, automatic: false))
        #expect(outcome == .notSent)
    }

    @Test("A stopped watch keeps reading the sensor and keeps its glucose alarms, unless superseded") func stoppedAlarms() async throws {
        var low = GlucoseAlert(type: .low)
        low.thresholdMgDL = 70
        let world = LoanFixture()
        try await world.startLoan(glucose: 100, alarms: [low])
        await world.reading(100)
        world.pod.holder = .phone
        await world.reading(95)
        try await Task.sleep(nanoseconds: 200_000_000)
        await world.host.serially {}
        #expect(world.host.state == .stopped(epoch: 1, reason: .foreignSession))
        let commands = world.pump?.commands.count
        await world.reading(62)
        #expect(world.notifier.pending[WatchLoanAlerts.glucosePrefix + low.id.uuidString] != nil)
        #expect(world.pump?.commands.count == commands, "alarms only, no commands")
    }

    @Test("Sensor and pod alerts show on the watch with the iPhone line, at the kit's time; none once superseded") func kitAlerts(
    ) async throws {
        func alert(_ name: String, manager: String, trigger: Alert.Trigger) -> Alert {
            let content = Alert.Content(title: name, body: "Kit text.", acknowledgeActionButtonLabel: "OK")
            return Alert(
                identifier: Alert.Identifier(managerIdentifier: manager, alertIdentifier: name),
                foregroundContent: content,
                backgroundContent: content,
                trigger: trigger
            )
        }
        let world = LoanFixture()
        try await world.startLoan()
        let cgm = WatchLoanCGM(files: world.files)
        cgm.host = world.host
        let failed = alert("sensorFailed", manager: "G7", trigger: .immediate)
        let expiring = alert("sensorExpiringImminently", manager: "G7", trigger: .delayed(interval: 3600))
        let podExpiring = alert("podExpiring", manager: "Omnipod", trigger: .delayed(interval: 600))
        await cgm.issueAlert(failed)
        await cgm.issueAlert(expiring)
        await world.host.issueKitAlert(podExpiring)

        let failedID = WatchLoanAlerts.kitPrefix + failed.identifier.value
        let expiringID = WatchLoanAlerts.kitPrefix + expiring.identifier.value
        let podID = WatchLoanAlerts.kitPrefix + podExpiring.identifier.value
        #expect(world.notifier.pending[failedID]?.date == nil, "shown at once")
        #expect(world.notifier.bodies[failedID] == "Kit text.\n" + WatchLoanAlerts.sensorNeedsPhone)
        #expect(world.notifier.pending[expiringID]?.date == world.clock.addingTimeInterval(3600))
        #expect(world.notifier.pending[podID]?.date == world.clock.addingTimeInterval(600))
        #expect(
            world.notifier.bodies[podID] == "Kit text.\n" + WatchLoanAlerts.podNeedsPhone(kind: .pump),
            "the double is neither a pod nor a patch"
        )

        await cgm.retractAlert(identifier: failed.identifier)
        #expect(world.notifier.pending[failedID] == nil)
        await cgm.retire()
        #expect(world.notifier.pending[expiringID] == nil, "the phone keeps the sensor's alerts after the loan")

        await world.host.receive([WatchLoanWireKey.message: try WatchLoanWire.encode(WatchLoanStop(kind: .revoke, epoch: 2))])
        #expect(world.host.state == .stopped(epoch: 1, reason: .superseded))
        await cgm.issueAlert(failed)
        #expect(world.notifier.pending[failedID] == nil, "superseded: the phone has the sensor and its alerts")
    }

    @Test(
        "After a relaunch in the loan, the sensor's manager still goes back to the watch's own reading"
    ) func handBackAfterRelaunch(
    ) async throws {
        let world = LoanFixture()
        let phone = G6CGMManager(state: G6CGMManagerState(transmitterID: "8TEST1", isOnboarded: true))
        let export = try PropertyListSerialization.data(
            fromPropertyList: phone.exportConfiguration().rawValue, format: .binary, options: 0
        )
        await WatchLoanCGM(files: world.files).adopt(export: export)
        try await WatchLoanFiles.io {}

        let relaunched = WatchLoanCGM(files: world.files)
        relaunched.restore()
        #expect(relaunched.isActive)
        await relaunched.retire()
        let returned = WatchCGMHost.shared.cgmManager
        #expect(returned is G6CGMManager)

        _ = await WatchCGMHost.shared.lendSensor(for: phone.exportConfiguration())
        await returned?.delete()
        WatchCGMHost.shared.sensorReturned(localState: nil)
    }

    @Test("G-1: every watch state that may not dose has a notice pending or shown on the watch") func alarmCoverage() async throws {
        let unanswered = LoanFixture()
        unanswered.requestTimeout = 0.3
        unanswered.host = unanswered.makeHost()
        await unanswered.host.startTapped()
        guard case .requesting = unanswered.host.state else {
            Issue.record("Start didn't request")
            return
        }
        #expect(unanswered.notifier.pending[WatchLoanAlerts.requestTimeoutID]?.date == unanswered.clock.addingTimeInterval(0.3))
        try await Task.sleep(nanoseconds: 700_000_000)
        await unanswered.host.serially {}
        #expect(unanswered.host.state == .idle(epoch: 0))
        #expect(unanswered.notifier.pending[WatchLoanAlerts.requestTimeoutID] == nil, "replaced by the notice shown now")
        #expect(unanswered.notifier.posted.contains { $0.hasPrefix("trio.loan.alert.") })

        let world = LoanFixture()
        try await world.startLoan()
        #expect(world.notifier.pending[WatchLoanAlerts.requestTimeoutID] == nil, "the grant came: no notice")
        await world.reading(160)
        await world.host.endTapped()
        #expect(world.host.state == .returning(epoch: 1))
        #expect(!world.notifier.notLooping.isEmpty)

        let stopped = LoanFixture()
        try await stopped.startLoan()
        await stopped.reading(160)
        stopped.pod.holder = .phone
        await stopped.reading(160)
        try await Task.sleep(nanoseconds: 200_000_000)
        await stopped.host.serially {}
        #expect(stopped.host.state == .stopped(epoch: 1, reason: .foreignSession))
        #expect(!stopped.notifier.notLooping.isEmpty)

        try Data("not json".utf8).write(to: stopped.files.url(.state))
        await stopped.relaunch()
        #expect(stopped.host.state == .stopped(epoch: 0, reason: .unconfirmed))
        #expect(!stopped.notifier.notLooping.isEmpty)
    }

    @Test(
        "An unreadable state file is a stop: nothing is commanded, the user is told, the pod released (W38)"
    ) func unreadableState() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        try Data("not json".utf8).write(to: world.files.url(.state))
        await world.relaunch()
        #expect(world.host.state == .stopped(epoch: 0, reason: .unconfirmed))
        #expect(world.pump?.releaseCalls == 1)
        #expect(world.notifier.posted.contains { $0.hasPrefix("trio.loan.alert.") })
        #expect(world.violations.isEmpty)
    }

    @Test("Acknowledging a stop books an unsettled bolus and sends it before forgetting it") func retireBooks() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        world.pump?.commandError = .communication(nil)
        world.pump?.makesDeliveryUncertainOnError = true
        await world.host.requestBolus(units: 1)
        #expect(world.host.intents.count == 1)
        await world.host.receive([WatchLoanWireKey.message: try WatchLoanWire.encode(WatchLoanStop(kind: .revoke, epoch: 2))])
        await world.host.stopAcknowledged()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(world.host.state == .idle(epoch: 1))
        #expect(world.host.intents.isEmpty)
        let lastBatch = try #require(world.transport.batches.last)
        #expect(lastBatch.pumpEvents.contains { $0.dose.type == .bolus && $0.dose.deliveredUnits == 1 })
        #expect(world.notifier.posted.contains("trio.loan.bookedIntent"))
    }

    @Test("Not-looping series: armed at holding, moved only by a confirmed cycle, removed at hand-back") func deadMan() async throws {
        let world = LoanFixture()
        let start = world.clock
        try await world.startLoan()
        let armed = world.notifier.notLooping
        #expect(armed.count == 10)
        #expect(abs(armed[0].timeIntervalSince(start) - 20 * 60) < 5)
        #expect(abs(armed[5].timeIntervalSince(start) - 120 * 60) < 5)
        #expect(abs(armed[9].timeIntervalSince(start) - 6 * 3600) < 5, "hourly to the 6-hour resume horizon")

        await world.reading(160)
        let moved = world.notifier.notLooping
        #expect(moved[0] > armed[0])
        // the phone's pill shows this loop's age, not the batch's (G-2)
        #expect(world.host.loop.lastConfirmedCycleAt != nil)
        #expect(world.transport.batches.last?.lastLoopAt == world.host.loop.lastConfirmedCycleAt)
        // and this cycle's values for the phone's Home
        #expect(world.transport.batches.last?.loopStatus?.at == world.host.loop.lastCycleAt)
        #expect(world.transport.batches.last?.loopStatus?.iob == world.host.loop.iob)

        await world.host.endTapped()
        #expect(world.host.state == .returning(epoch: 1))
        #expect(world.transport.messages.last?.kind == .handBack)
        await world.host.receive(try world.payload(WatchLoanMessage(epoch: 1, kind: .handBackAck)))
        #expect(world.host.state == .idle(epoch: 1))
        #expect(world.notifier.notLooping.isEmpty)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(world.host.pump == nil)
        #expect(try world.files.read(.pumpState) == nil)
        #expect(world.violations.isEmpty)
    }

    @Test("Glucose alarms use the grant's list: fire on a low reading, retract on recovery") func glucoseAlarms() async throws {
        var low = GlucoseAlert(type: .low)
        low.thresholdMgDL = 70
        let world = LoanFixture()
        try await world.startLoan(glucose: 100, alarms: [low])
        let id = WatchLoanAlerts.glucosePrefix + low.id.uuidString
        await world.reading(62)
        #expect(world.notifier.pending[id] != nil)
        await world.reading(80)
        #expect(world.notifier.pending[id] == nil)
    }

    @Test("Bolus states: refused over max bolus, then requested to done") func bolusFlow() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        await world.host.requestBolus(units: 11)
        guard case .failed = world.host.bolus else {
            Issue.record("over max bolus not refused: \(world.host.bolus)")
            return
        }
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus 11") } == false)

        await world.host.requestBolus(units: 0.5, carbs: 10)
        #expect(world.host.bolus == .done)
        #expect(world.pump?.commands.contains("bolus 0.5 U") == true)
        #expect(world.host.records.snapshot.carbs.first?.carbs == 10)

        // entered by hand: a second bolus right after the first goes, as on the phone's bolus screen
        await world.host.requestBolus(units: 0.5)
        #expect(world.host.bolus == .done)
        #expect(world.pump?.commands.filter { $0 == "bolus 0.5 U" }.count == 2)
        #expect(world.violations.isEmpty)
    }

    @Test("Over max IOB asks to confirm; a confirmation goes, an expired one asks again") func maxIOBConfirm() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        await world.host.requestBolus(units: 7, carbs: 20)
        guard case .needsConfirmation = world.host.bolus else {
            Issue.record("over max IOB not asked: \(world.host.bolus)")
            return
        }
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus") } == false)
        #expect(world.host.records.snapshot.carbs.first?.carbs == 20, "carbs saved while the bolus waits")

        await world.host.confirmBolus()
        #expect(world.host.bolus == .done)
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus 7") } == true)

        await world.host.requestBolus(units: 1)
        guard case .needsConfirmation = world.host.bolus else {
            Issue.record("over max IOB not asked again: \(world.host.bolus)")
            return
        }
        world.clock = world.clock.addingTimeInterval(Double(BolusSafetyCheck.overrideLifetimeMinutes * 60 + 1))
        await world.host.confirmBolus()
        guard case .needsConfirmation = world.host.bolus else {
            Issue.record("expired confirmation not asked again: \(world.host.bolus)")
            return
        }
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus 1") } == false)
        #expect(world.violations.isEmpty)
    }

    @Test("A cycle during a bolus sends nothing; the watch loops again once its bolus is delivered") func cycleDuringBolus(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 160)
        await world.reading(160)
        let pump = try #require(world.pump)
        pump.bolusDuration = 1
        let cycles = world.host.cycleInfo.summary.cycles

        let bolus = Task { await world.host.requestBolus(units: 0.5) }
        while pump.bolusState == .noBolus {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // still running at the reading 5 minutes on
        pump.bolusState = missedBolus(endedAgo: -60, at: world.clock.addingTimeInterval(5 * 60))
        let commands = pump.commands
        await world.reading(160)
        #expect(pump.commands == commands, "nothing sent while the bolus runs")
        #expect(world.host.cycleInfo.lastResult == TrioOnWatchStatus.CycleResult.bolusRunning)
        #expect(world.host.cycleInfo.summary.cycles == cycles, "a skip isn't a failed cycle")
        #expect(world.host.uiStatus().lastCycleAt == world.host.uiStatus().lastLoopAt, "no couldn't-reach line")
        let loopBefore = world.host.cycleInfo.lastConfirmedCycleAt

        await bolus.value
        let started = try #require(world.transport.batches.lastIndex { $0.bolus != nil })
        let end = try #require(world.transport.batches.dropFirst(started + 1).first)
        #expect(end.lastLoopAt == loopBefore, "the phone hears the end before the loop that waited for it")
        #expect(world.host.bolus == .done)
        #expect(world.host.cycleInfo.summary.cycles == cycles + 1, "looped after the bolus")
        #expect(world.host.cycleInfo.lastResult != TrioOnWatchStatus.CycleResult.bolusRunning)
        #expect(world.violations.isEmpty)
    }

    @Test("A bolus reports its progress to the phone; the phone's cancel stops only that bolus") func phoneCancelsBolus(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 160)
        await world.reading(160)
        let pump = try #require(world.pump)
        pump.bolusDuration = 30
        let bolus = Task { await world.host.requestBolus(units: 1) }
        while world.host.bolusDelivery == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let running = try #require(world.host.bolusDelivery)
        #expect(running.units == 1)
        #expect(world.transport.batches.last?.bolus == running, "the phone hears of it at the start")
        try await Task.sleep(nanoseconds: 5_500_000_000)
        #expect(world.transport.batches.filter { $0.bolus != nil }.count == 1, "then counts on by itself")

        await world.host.receive(try world.phoneRequest(.cancelBolus(startedAt: running.startedAt.addingTimeInterval(-60))))
        #expect(pump.bolusState != .noBolus, "a cancel for another bolus stops nothing")
        await world.host.receive(try world.phoneRequest(.cancelBolus(startedAt: running.startedAt)))
        await bolus.value
        #expect(world.host.bolus == .cancelled)
        #expect(world.host.bolusDelivery == nil)
        #expect(world.transport.batches.last?.bolus == nil, "the phone hears it ended")
        #expect(world.phoneResults.count == 2)
        guard case .refused = world.phoneResults.first else {
            Issue.record("a cancel for another bolus was not refused: \(world.phoneResults)")
            return
        }
        #expect(world.phoneResults.last == .done)
        #expect(world.violations.isEmpty)
    }

    @Test("A meal bolus from the iPhone runs once on the watch, carbs first, and answers done") func phoneBolus() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        let payload = try world.phoneRequest(.bolus(units: Decimal(string: "0.52")!, carbs: 10))
        await world.host.receive(payload)
        await world.host.receive(payload)
        #expect(world.pump?.commands.filter { $0 == "bolus 0.5 U" }.count == 1, "rounded to the pump's step, run once")
        #expect(world.host.records.snapshot.carbs.map(\.carbs) == [10])
        #expect(world.phoneResults == [.done])
        #expect(world.violations.isEmpty)
    }

    @Test("A bolus asked for while an SMB runs waits for it to finish, then goes through once") func bolusWaitsForSMB(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        let pump = try #require(world.pump)
        pump.bolusState = .inProgress(DoseEntry(
            type: .bolus, startDate: world.clock, endDate: world.clock, value: 0.3, unit: .units,
            doseId: nil, deliveredUnits: 0.3, automatic: true
        ))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { pump.bolusState = .noBolus }
        await world.host.receive(try world.phoneRequest(.bolus(units: 0.5, carbs: 0)))
        #expect(pump.commands.filter { $0 == "bolus 0.5 U" } == ["bolus 0.5 U"])
        #expect(world.phoneResults == [.done])
        #expect(world.violations.isEmpty)
    }

    /// As the kit shows a bolus whose end it missed: the link was cut while it ran.
    private func missedBolus(endedAgo: TimeInterval, at now: Date) -> PumpManagerStatus.BolusState {
        .inProgress(DoseEntry(
            type: .bolus, startDate: now.addingTimeInterval(-endedAgo - 80), endDate: now.addingTimeInterval(-endedAgo),
            value: 2, unit: .units, doseId: nil, deliveredUnits: nil, automatic: false, isMutable: true
        ))
    }

    @Test("A bolus behind one whose end was missed asks the pump, then goes through once") func bolusAsksPump() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        let pump = try #require(world.pump)
        world.clock = world.clock.addingTimeInterval(60)
        pump.bolusState = missedBolus(endedAgo: 60, at: world.clock)
        pump.statusEndsBolus = true
        await world.host.receive(try world.phoneRequest(.bolus(units: 0.5, carbs: 0)))
        #expect(pump.commands.filter { $0 == "bolus 0.5 U" }.count == 1)
        #expect(world.phoneResults == [.done])
        #expect(world.violations.isEmpty)
    }

    @Test("The pump isn't asked about a bolus before it should be over") func runningBolusIsNotRead() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        let pump = try #require(world.pump)
        world.clock = world.clock.addingTimeInterval(60)
        for endedAgo in [-60, 0, WatchLoopPolicy.bolusEndMargin - 1] {
            pump.bolusState = missedBolus(endedAgo: endedAgo, at: world.clock)
            let reads = pump.aheadReads
            #expect(await world.host.settleFinishedBolus(pump))
            #expect(pump.aheadReads == reads, "ended \(endedAgo) s ago")
        }
    }

    @Test("A cycle after a missed bolus end asks the pump; one it doesn't answer counts as no contact", arguments: [
        true,
        false
    ]) func cycleAsksPump(answers: Bool) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 160)
        await world.reading(160)
        let pump = try #require(world.pump)
        pump.skipsCurrentRead = true
        pump.statusIsFresh = answers
        pump.statusEndsBolus = answers
        pump.lastSync = world.clock.addingTimeInterval(4 * 60)
        pump.bolusState = missedBolus(endedAgo: 60, at: world.clock.addingTimeInterval(5 * 60))
        await world.reading(160)
        #expect(world.host.cycleInfo.lastResult != TrioOnWatchStatus.CycleResult.bolusRunning)
        #expect((world.host.cycleInfo.podContactFailures == 0) == answers)
        #expect(world.violations.isEmpty)
    }

    @Test("Three background links cut in a row ask for a restart once; one that holds in front changes nothing") func linkCuts(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        let id = "trio.loan.restartWatch"
        // the seconds between the cuts of a real block
        world.host.notePumpLink(cut: true)
        world.clock = world.clock.addingTimeInterval(304)
        world.foreground = true
        world.host.notePumpLink(cut: false)
        world.foreground = false
        world.clock = world.clock.addingTimeInterval(597)
        world.host.notePumpLink(cut: true)
        #expect(!world.notifier.posted.contains(id))
        world.clock = world.clock.addingTimeInterval(4)
        world.host.notePumpLink(cut: true)
        world.host.notePumpLink(cut: true)
        #expect(world.notifier.posted.filter { $0 == id }.count == 1)
        guard case .holding = world.host.state else {
            Issue.record("the pump went back by itself")
            return
        }
    }

    @Test("A background link that holds starts the count over") func linkHolds() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        for cut in [true, true, false, true, true] { world.host.notePumpLink(cut: cut) }
        #expect(!world.notifier.posted.contains("trio.loan.restartWatch"))
    }

    @Test("MedtrumKit's log lines tell a cut link from one that holds") func linkLines() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        let pump = try #require(world.pump)
        let delegate = try #require(pump.pumpManagerDelegate)
        func log(_ line: String) async throws {
            delegate.deviceManager(pump, logEventForDeviceIdentifier: nil, type: .delegate, message: line, completion: nil)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await log(
            "[INFO] BluetoothManager.swift - centralManager(_:didDisconnectPeripheral:error:)#844: Disconnected during the connect sequence"
        )
        #expect(world.host.linkCuts.count == 1)
        try await log("[INFO] BluetoothManager.swift - centralManager(_:didConnect:)#704: Connected to pump: MT!")
        #expect(world.host.linkCuts.count == 1, "connected, but not usable yet")
        try await log("[INFO] PeripheralManager.swift - subscribe()#235: Connected to pump!")
        #expect(world.host.linkCuts.isEmpty)
    }

    @Test("A request from iPhone that is too late or for another loan does nothing and says so") func phoneRequestRefused(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        let issuedAt = world.clock
        world.clock = issuedAt.addingTimeInterval(WatchLoanTreatmentRequest.liveLifetime + 1)
        await world.host.receive(try world.phoneRequest(.bolus(units: 0.5, carbs: 10), issuedAt: issuedAt))
        await world.host.receive(try world.phoneRequest(.suspend, epoch: 2))
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus") || $0 == "suspend" } == false)
        #expect(world.host.records.snapshot.carbs.isEmpty)
        #expect(world.phoneResults.count == 2)
        #expect(world.phoneResults.allSatisfy { if case .refused = $0 { true } else { false } })
        #expect(world.violations.isEmpty)
    }

    @Test("External insulin from iPhone is counted and never reaches the pump") func phoneExternalInsulin(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 160)
        await world.reading(160)
        let iobBefore = try #require(world.host.lastOutputs?.iob.first?.iob)
        let given = world.clock.addingTimeInterval(-60)
        let request = try world.phoneRequest(
            .externalInsulin(units: Decimal(string: "2.37")!, carbs: 20, at: given)
        )
        await world.host.receive(request)
        await world.host.receive(request)

        #expect(world.phoneResults.allSatisfy { $0 == .done })
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus") } == false)
        let history = world.host.records.loopRecords(bolusIncrement: 0.05).pumpHistory.filter { $0.isExternal == true }
        #expect(history.count == 1 && history.first?.amount == Decimal(string: "2.37"))
        #expect(world.host.records.snapshot.carbs.map(\.carbs) == [20])
        let iobAfter = try #require(world.host.lastOutputs?.iob.first?.iob)
        #expect(iobAfter - iobBefore > 2, "the cycle after it counts it")

        let sent = world.transport.batches.flatMap(\.pumpEvents).filter(\.dose.manuallyEntered)
        #expect(sent.first?.dose.isMutable == false)
        #expect(world.violations.isEmpty)
    }

    @Test("External insulin over the limit or for another loan is not saved") func externalInsulinRefused(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.host.receive(try world.phoneRequest(
            .externalInsulin(units: 31, carbs: 20, at: world.clock)
        ))
        await world.host.receive(try world.phoneRequest(
            .externalInsulin(units: 1, carbs: 0, at: world.clock), epoch: 2
        ))
        #expect(world.phoneResults.count == 2)
        #expect(world.phoneResults.allSatisfy { if case .refused = $0 { true } else { false } })
        #expect(!world.host.records.snapshot.pumpEvents.values.contains { $0.record.dose.manuallyEntered })
        #expect(world.host.records.snapshot.carbs.isEmpty)
    }

    @Test("An external dose of the same size never confirms a pump bolus") func externalIsNotThePumps() async throws {
        let files = LoanFixture().files
        let store = WatchLoanRecordStore(files: files)
        let now = Date()
        let intent = WatchDoseIntent(
            id: UUID(),
            kind: .bolus(units: 2, automatic: false),
            createdAt: now,
            epoch: 1,
            addsInsulin: true
        )
        try await WatchLoanFiles.io {
            try store.reset(epoch: 1, pulseUnits: 0.05)
            try store.storeExternalInsulin(units: 2, at: now, id: UUID(), carbs: nil, now: now)
        }
        #expect(!store.kitRecorded(intent))
        try await WatchLoanFiles.io {
            try store.book(intent)
            try store.storeExternalInsulin(units: 2, at: now, id: UUID(), carbs: nil, now: now)
        }
        #expect(store.snapshot.pumpEvents.count == 3, "the booking stays next to both")
    }

    @Test("The watch's bolus checks refuse a bolus from iPhone and never leave it waiting for the crown") func phoneBolusChecks(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 120)
        await world.reading(120)
        await world.host.receive(try world.phoneRequest(.bolus(units: 11, carbs: 0)))
        await world.host.receive(try world.phoneRequest(.bolus(units: 7, carbs: 20)))
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus") } == false)
        #expect(world.host.pendingBolus == nil, "no confirmation left waiting on the watch")
        guard world.phoneResults.count == 2,
              case let .refused(maxBolus) = world.phoneResults[0],
              case let .refused(maxIOB) = world.phoneResults[1]
        else {
            Issue.record("not refused: \(world.phoneResults)")
            return
        }
        #expect(!maxBolus.contains("carbs"))
        #expect(maxIOB.contains("carbs were saved"), "the user learns the carbs stay")
        #expect(world.host.records.snapshot.carbs.map(\.carbs) == [20])
        #expect(world.violations.isEmpty)
    }

    @Test("A bolus from iPhone at very low glucose is refused where the watch would ask; nothing saved") func phoneBolusLow(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 50)
        await world.reading(50)
        #expect(world.host.lowGlucoseBolusWarning()?.shouldConfirm == true)
        await world.host.receive(try world.phoneRequest(.bolus(units: 0.5, carbs: 10)))
        #expect(world.pump?.commands.contains { $0.hasPrefix("bolus") } == false)
        #expect(world.host.records.snapshot.carbs.isEmpty)
        guard case let .refused(reason) = world.phoneResults.first else {
            Issue.record("not refused: \(world.phoneResults)")
            return
        }
        #expect(reason.hasPrefix("Glucose is very low."))
    }

    @Test("Carbs, presets, cancels, suspend and resume from iPhone run on the watch and answer done") func phoneControls(
    ) async throws {
        let world = LoanFixture()
        let preset = WatchLoanSnapshot.TempTargetPreset(id: "walk", name: "Walk", target: 140, duration: 30)
        world.tempTargetPresets = [preset]
        try await world.startLoan()
        let entered = world.clock.addingTimeInterval(-600)
        for treatment: WatchLoanTreatment in [
            .carbs(grams: 15, at: entered),
            .startAdjustment(.tempTarget, presetID: "walk"),
            .cancelTempTarget,
            .cancelOverride,
            .suspend,
            .resume
        ] {
            await world.host.receive(try world.phoneRequest(treatment))
        }
        #expect(world.phoneResults == Array(repeating: .done, count: 6))
        #expect(world.host.records.snapshot.carbs.first?.createdAt == entered, "carbs keep the time entered on iPhone")
        #expect(world.pump?.commands.contains("suspend") == true && world.pump?.commands.contains("resume") == true)

        await world.host.receive(try world.phoneRequest(.startAdjustment(.override, presetID: "unknown")))
        guard case .refused = world.phoneResults.last else {
            Issue.record("unknown preset not refused")
            return
        }
        #expect(world.violations.isEmpty)
    }

    @Test("A preset from iPhone is confirmed and in the phone's records before the watch loops") func phonePresetAnswersFirst(
    ) async throws {
        let world = LoanFixture()
        world.tempTargetPresets = [WatchLoanSnapshot.TempTargetPreset(id: "walk", name: "Walk", target: 140, duration: 30)]
        try await world.startLoan()
        let pump = try #require(world.pump)
        let commands = pump.commands.count
        let batches = world.transport.batches.count
        var commandsWhenAnswered: Int?
        var changeWhenAnswered: String?
        await world.host.startAdjustmentConfirmed(.tempTarget, presetID: "walk") { saved in
            #expect(saved)
            commandsWhenAnswered = pump.commands.count
            changeWhenAnswered = world.transport.batches.dropFirst(batches).last?.adjustmentChanges?.last?.presetID
        }
        #expect(commandsWhenAnswered == commands, "no pump contact before the answer")
        #expect(changeWhenAnswered == "walk")
        #expect(world.violations.isEmpty)
    }

    @Test("The watch's UKF continues the phone's learning and sends what it learned back") func smootherLearning() async throws {
        let world = LoanFixture()
        let grant = UnscentedKalmanFilter.PersistedState(
            learnedR: UnscentedKalmanFilter().persistedState.learnedR,
            lastProcessedTimestamp: Int64(world.clock.addingTimeInterval(-120).timeIntervalSince1970 * 1000),
            sensorSessionId: 7
        )
        world.smootherState = grant
        try await world.startLoan(glucose: 120)
        await world.reading(124)
        await world.reading(131)
        let sent = try #require(world.transport.batches.last?.smootherState)
        #expect(sent.sensorSessionId == 7, "no learning reset: one learner across both devices")
        #expect(sent.lastProcessedTimestamp > grant.lastProcessedTimestamp)
    }

    @Test("A snooze from the iPhone lengthens the watch's own and never shortens it") func phoneSnooze() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        let now = world.host.env.now()
        world.host.snoozeAlarms(minutes: 30)
        let watchSnooze = world.host.snoozedUntil
        #expect(watchSnooze > now)

        world.host.adoptPhoneSnooze(until: now.addingTimeInterval(10 * 60))
        #expect(world.host.snoozedUntil == watchSnooze, "an older iPhone state doesn't shorten it")
        world.host.adoptPhoneSnooze(until: now.addingTimeInterval(60 * 60))
        #expect(world.host.snoozedUntil == now.addingTimeInterval(60 * 60))

        world.host.snoozeAlarms(minutes: 0)
        #expect(world.host.snoozedUntil <= now)
    }

    @Test("Suspend and resume, cancel the override and the temp target") func watchControls() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.host.suspendInsulin()
        #expect(world.pump?.commands.last == "suspend")
        await world.host.resumeInsulin()
        #expect(world.pump?.commands.contains("resume") == true)
        await world.host.cancelOverride()
        await world.host.cancelTempTarget()
        #expect(world.host.records.snapshot.overrideChange?.presetID == nil)
        #expect(world.host.records.snapshot.overrideChange != nil)
        #expect(world.host.records.snapshot.tempTargetChange != nil)
        #expect(world.transport.batches.last?.adjustmentChanges?.count == 2, "the phone hears about both stops")
        #expect(world.violations.isEmpty)
    }

    @Test("A temp target preset started on the watch runs there and goes to the phone") func startTempTargetPreset() async throws {
        let world = LoanFixture()
        let preset = WatchLoanSnapshot.TempTargetPreset(id: UUID().uuidString, name: "Activity", target: 150, duration: 60)
        world.tempTargetPresets = [preset]
        try await world.startLoan()
        #expect(world.host.uiStatus().tempTargetPresets.map(\.name) == ["Activity"])

        #expect(await world.host.startAdjustmentConfirmed(.tempTarget, presetID: preset.id))
        #expect(world.host.uiStatus().tempTarget?.name == "Activity")
        let change = try #require(world.transport.batches.last?.adjustmentChanges?.first { $0.kind == .tempTarget })
        #expect(change.presetID == preset.id)
        #expect(await world.host.startAdjustmentConfirmed(.tempTarget, presetID: "unknown") == false)
    }

    @Test("An override preset started on the watch shows as running and goes to the phone") func startOverridePreset() async throws {
        let world = LoanFixture()
        world.overridePresets = [.init(
            id: "gym",
            name: "Gym",
            state: OrefInputs.OverrideState(
                enabled: false, percentage: 80, indefinite: true, smbIsOff: false, target: nil, duration: nil,
                advancedSettings: false, isfAndCr: true, isf: true, cr: true, smbIsScheduledOff: false,
                start: nil, end: nil, smbMinutes: nil, uamMinutes: nil
            ),
            indefinite: true,
            duration: nil
        )]
        try await world.startLoan()

        #expect(await world.host.startAdjustmentConfirmed(.override, presetID: "gym"))
        let running = try #require(world.host.uiStatus().override)
        #expect(running.name == "Gym" && running.endsAt == nil)
        #expect(
            world.transport.batches.last?.adjustmentChanges?
                .contains { $0.kind == .override && $0.presetID == "gym" } == true
        )
    }

    @Test("The loop page gets the loop's reasoning and eventual glucose after a cycle") func loopPageValues() async throws {
        let world = LoanFixture()
        try await world.startLoan(glucose: 180)
        await world.reading(185)
        let status = world.host.uiStatus()
        #expect(status.reason?.isEmpty == false)
        #expect(status.eventualGlucose != nil)
    }

    @Test("An unacknowledged hand-back goes again while the phone is reachable, and stops at the ack (W17)") func handBackResend(
    ) async throws {
        let world = LoanFixture()
        world.handBackResend = 0.1
        world.host = world.makeHost()
        try await world.startLoan()
        await world.reading(160)
        func handBacks() -> Int { world.transport.messages.filter { $0.kind == .handBack }.count }
        world.transport.isReachable = false
        await world.host.endTapped()
        #expect(world.host.state == .returning(epoch: 1))
        #expect(handBacks() == 1)
        try await Task.sleep(nanoseconds: 350_000_000)
        #expect(handBacks() == 1, "unreachable: the queued copy is enough")
        world.transport.isReachable = true
        try await Task.sleep(nanoseconds: 350_000_000)
        await world.host.serially {}
        #expect(handBacks() >= 2)
        await world.host.receive(try world.payload(WatchLoanMessage(epoch: 1, kind: .handBackAck)))
        #expect(world.host.state == .idle(epoch: 1))
        let acked = handBacks()
        try await Task.sleep(nanoseconds: 350_000_000)
        #expect(handBacks() == acked)
    }

    @Test(
        "Suspend reminders: every 30 min for 4 h; gone when a cycle reads insulin running, at End, Take Back or a stop"
    ) func suspendReminders() async throws {
        func reminders(_ world: LoanFixture) -> [Date] {
            world.notifier.pending.filter { $0.key.hasPrefix(WatchLoanHost.suspendReminderPrefix) }.compactMap(\.value.date)
                .sorted()
        }
        func suspended() async throws -> LoanFixture {
            let world = LoanFixture()
            try await world.startLoan()
            await world.reading(160)
            let confirmed = await world.host.suspendInsulinConfirmed()
            #expect(confirmed)
            let pending = reminders(world)
            #expect(pending.count == 8)
            #expect(pending.first == world.clock.addingTimeInterval(30 * 60))
            #expect(pending.last == world.clock.addingTimeInterval(4 * 3600), "no reminder after 4 h")
            return world
        }

        let resumedElsewhere = try await suspended()
        await resumedElsewhere.reading(160)
        #expect(reminders(resumedElsewhere).count == 8, "still suspended: kept")
        resumedElsewhere.pump?.resumeDelivery { _ in }
        await resumedElsewhere.reading(160)
        #expect(reminders(resumedElsewhere).isEmpty, "the pump read shows insulin running")

        let resumedHere = try await suspended()
        let resumed = await resumedHere.host.resumeInsulinConfirmed()
        #expect(resumed)
        #expect(reminders(resumedHere).isEmpty)

        let ended = try await suspended()
        await ended.host.endTapped()
        #expect(ended.host.state == .returning(epoch: 1))
        #expect(reminders(ended).isEmpty)

        let takenBack = try await suspended()
        await takenBack.host.receive([WatchLoanWireKey.message: try WatchLoanWire.encode(WatchLoanStop(kind: .revoke, epoch: 2))])
        #expect(takenBack.host.state == .stopped(epoch: 1, reason: .superseded))
        #expect(reminders(takenBack).isEmpty)

        let stopped = try await suspended()
        stopped.pod.holder = .phone
        await stopped.reading(160)
        try await Task.sleep(nanoseconds: 200_000_000)
        await stopped.host.serially {}
        #expect(stopped.host.state == .stopped(epoch: 1, reason: .foreignSession))
        #expect(reminders(stopped).isEmpty)
    }

    @Test("Start is refused on an older watch or without time-sensitive notifications") func startRefusals() async throws {
        let world = LoanFixture()
        world.model = "Watch5,9"
        await world.host.startTapped()
        #expect(world.host.state == .idle(epoch: 0))
        #expect(world.transport.messages.isEmpty)
        world.model = "Watch6,10"
        world.notificationsAllowed = false
        await world.host.startTapped()
        #expect(world.host.state == .idle(epoch: 0))
        world.notificationsAllowed = true
        world.battery = 0.24
        await world.host.startTapped()
        #expect(world.host.state == .idle(epoch: 0))
        world.battery = 0.9
        await world.host.startTapped()
        guard case .requesting = world.host.state else {
            Issue.record("a supported watch with alerts allowed starts")
            return
        }
    }

    @Test("Start is refused until the watch has paired with the sensor, also when the iPhone asks") func startNeedsPairedSensor() async {
        let world = LoanFixture()
        world.sensorIsPaired = false
        await world.host.startTapped()
        #expect(world.host.state == .idle(epoch: 0))
        #expect(world.transport.messages.isEmpty)
        #expect(await world.host.startAskedByPhone() == .sensorNotPaired)
        #expect(world.host.state == .idle(epoch: 0))
        world.sensorIsPaired = true
        #expect(await world.host.startAskedByPhone() == nil)
    }

    @Test("A daily summary counts readings, cycles and wakes, and starts over each day") func dailySummary() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.host.noteWake("WKBluetoothAlertRefreshBackgroundTask")
        await world.reading(160)
        await world.reading(160)
        var summary = world.host.cycleInfo.summary
        #expect(summary.readings == 2 && summary.cycles == 2 && summary.confirmed == 2)
        #expect(summary.wakes["WKBluetoothAlertRefreshBackgroundTask"] == 1)
        #expect(WatchLoanHost.summaryLine(summary, until: world.clock, battery: 1).contains("readings 2"))
        world.clock = world.clock.addingTimeInterval(24 * 3600)
        await world.host.noteWake("WKApplicationRefreshBackgroundTask")
        summary = world.host.cycleInfo.summary
        #expect(summary.readings == 0 && summary.wakes == ["WKApplicationRefreshBackgroundTask": 1])
    }

    @Test("A phone reading fills in only a reading the watch's sensor missed, and loops on it") func phoneReadings() async throws {
        let world = LoanFixture()
        try await world.startLoan()
        await world.reading(160)
        let cycles = world.host.cycleInfo.summary.cycles

        // the watch's own reading arrives too: the phone's copy is dropped
        world.clock = world.clock.addingTimeInterval(5 * 60)
        let same = LoanFixture.readings(now: world.clock, count: 1, value: 150, newestAgo: 5)
        await world.host.receivePhoneReadings(same)
        await world.host.receiveReadings(LoanFixture.readings(now: world.clock, count: 1, value: 151, newestAgo: 3))
        world.clock = world.clock.addingTimeInterval(70)
        await world.host.usePhoneReadings()
        #expect(world.host.cycleInfo.phoneReadings == nil)
        #expect(world.host.pendingPhoneReadings.isEmpty)
        #expect(world.cgm.rechecks == 0)

        // the watch misses the next one: after the wait the phone's is stored, counted and looped on
        world.clock = world.clock.addingTimeInterval(4 * 60)
        await world.host.receivePhoneReadings(LoanFixture.readings(now: world.clock, count: 1, value: 140, newestAgo: 10))
        #expect(world.host.cycleInfo.phoneReadings == nil)
        world.clock = world.clock.addingTimeInterval(15)
        await world.host.usePhoneReadings()
        #expect(world.host.cycleInfo.phoneReadings == 1)
        #expect(world.cgm.rechecks == 1, "a missed reading asks for the sensor anew")
        #expect(world.host.cycleInfo.summary.cycles == cycles + 2)

        // the watch's own copy coming in after that is dropped: no second loop
        await world.host.receiveReadings(LoanFixture.readings(now: world.clock, count: 1, value: 141, newestAgo: 25))
        #expect(world.host.cycleInfo.summary.cycles == cycles + 2)
    }

    @Test("End keeps asking the phone: it waits for reach and retries a silent one, within the window") func endAsksPhone(
    ) async throws {
        let world = LoanFixture()
        try await world.startLoan()

        world.transport.phoneEpoch = nil
        #expect(await world.host.phoneAnswers() == false)
        #expect(world.transport.messages.filter { $0.kind == .statusQuery }.count > 1)

        world.transport.isReachable = false
        world.transport.phoneEpoch = 1
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            world.transport.isReachable = true
        }
        #expect(await world.host.phoneAnswers())
    }

    @Test("Duplicate messages are dropped by their persisted id, across a relaunch") func dedupe() async throws {
        let world = LoanFixture()
        let query = try world.payload(WatchLoanMessage(epoch: 0, kind: .statusQuery))
        await world.host.receive(query)
        await world.host.receive(query)
        await world.relaunch()
        await world.host.receive(query)
        #expect(world.transport.messages.filter { if case .status = $0.kind { true } else { false } }.count == 1)
    }
}

/// Fixed-width integers on the watch path: arm64_32 watches have a 32-bit `Int`.
@Suite("Watch loan integer widths") struct WatchLoanIntegerWidthTests {
    @Test("Epochs, timestamps and counters above 2^31 survive their codecs") func wideValues() throws {
        let epoch = Int64(1) << 40
        let state = WatchLoanState.stopped(epoch: epoch, reason: .unconfirmed)
        #expect(try JSONDecoder().decode(WatchLoanState.self, from: JSONEncoder().encode(state)) == state)

        let intent = WatchDoseIntent(
            id: UUID(),
            kind: .bolus(units: 1, automatic: false),
            createdAt: Date(),
            epoch: epoch,
            addsInsulin: true,
            deliveredBefore: 3_000_000_000
        )
        #expect(try JSONDecoder().decode(WatchDoseIntent.self, from: JSONEncoder().encode(intent)) == intent)

        let reading = LoanFixture.readings(now: Date(timeIntervalSince1970: 4_000_000_000), count: 1, value: 100)[0]
        #expect(reading.date > Decimal(Int64(Int32.max)))
        let decoded = try JSONDecoder().decode(BloodGlucose.self, from: JSONEncoder().encode(reading))
        #expect(decoded.date == reading.date)
    }

    @Test("Stored integers in the watch's loan types are Int64 or small counts") func storedWidths() {
        // Mirror sees the stored properties; any plain Int must be a small count, never a time, epoch or id
        let allowed: Set<String> = [
            "batteryNotice",
            "podContactFailures",
            "minutes",
            "readings",
            "cycles",
            "confirmed",
            "budgetErrors",
            "confirmedLoops",
            "phoneReadings"
        ]
        let samples: [Any] = [
            WatchLoanCycleInfo(),
            WatchLoanCycleInfo.DailySummary(),
            WatchDoseIntent(id: UUID(), kind: .suspend, createdAt: Date(), epoch: 1, addsInsulin: false, deliveredBefore: nil),
            WatchLoanRecordStore.Contents(),
            WatchLoopRecords()
        ]
        for sample in samples {
            let narrow: [Any.Type] = [Int.self, Int?.self, UInt.self, Int32.self, Int32?.self]
            for child in Mirror(reflecting: sample).children where narrow.contains(where: { $0 == type(of: child.value) }) {
                #expect(allowed.contains(child.label ?? ""), "\(type(of: sample)).\(child.label ?? "?") is a plain Int")
            }
            for child in Mirror(reflecting: sample).children where child.label == "epoch" {
                #expect(child.value is Int64)
            }
        }
    }
}

@Suite("Watch loan pump kits") struct WatchLoanPumpKitTests {
    @Test("The saved pump state names its kit, so a relaunch rebuilds the same one") func savedStateNamesKit() {
        let pump = LoanPumpDouble(pod: PodModel())
        let saved = LoanPumpFactory.savedState(of: pump)
        #expect(saved[LoanPumpFactory.pluginKey] as? String == "LoanPumpDouble")
        #expect(saved["double"] as? Bool == true)
    }

    @Test("A grant for a kit the watch doesn't have is refused") func unknownKit() {
        let export = SharedPluginConfiguration(managerIdentifier: "Unknown", asOf: Date(), state: [:])
        #expect(LoanPumpFactory.kits.adopt(export, nil) == nil)
    }
}

import Combine
import CoreData
import CryptoKit
import Foundation
import G6SensorKit
import G7SensorKit
import HealthKit
import LoopKit
import LoopKitUI
import Swinject

/// The app side of `WatchLoanCoordinator`: pump, stores, alerts and the snapshot.
final class BaseWatchLoanPhoneHost: WatchLoanPhoneHost, Injectable {
    /// Older pump status than this refuses Start: the hand-off needs a pump that answers.
    static let pumpStatusMaxAge: TimeInterval = 15 * 60
    /// The phone's own glucose filter time: readings closer than this are the same reading.
    static let glucoseFilterTime: TimeInterval = 3.5 * 60

    @Injected() private var apsManager: APSManager!
    @Injected() private var deviceDataManager: DeviceDataManager!
    @Injected() private var fetchGlucoseManager: FetchGlucoseManager!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var fileStorage: FileStorage!
    @Injected() private var pumpHistoryStorage: PumpHistoryStorage!
    @Injected() private var carbsStorage: CarbsStorage!
    @Injected() private var glucoseStorage: GlucoseStorage!
    @Injected() private var tddStorage: TDDStorage!
    @Injected() private var trioAlertManager: TrioAlertManager!
    @Injected() private var notLoopingMonitor: NotLoopingMonitor!
    @Injected() private var adjustmentManager: AdjustmentManager!
    @Injected() private var tempTargetStorage: TempTargetsStorage!
    @Injected() private var overrideStorage: OverrideStorage!
    @Injected() private var keychain: Keychain!

    private let resolver: Resolver
    private let makeContext: () -> NSManagedObjectContext
    private var subscriptions = Set<AnyCancellable>()
    private lazy var openAPS = OpenAPS(
        storage: fileStorage,
        tddStorage: tddStorage,
        glucoseStorage: glucoseStorage,
        carbsStorage: carbsStorage,
        contextProvider: makeContext
    )
    /// While the watch-silence alarm is armed, the last batch it counts from; re-issued when a snooze changes.
    private var silenceAnchor: Date?

    init(resolver: Resolver, contextProvider: (() -> NSManagedObjectContext)? = nil) {
        self.resolver = resolver
        makeContext = contextProvider ?? { CoreDataStack.shared.newTaskContext() }
        injectServices(resolver)
        resolver.resolve(Broadcaster.self)?.register(SnoozeObserver.self, observer: self)
    }

    var pump: WatchLoanPumpAdapter? { WatchLoanPumpAdapter(deviceDataManager.pumpManager) }

    // resolved late: the watch manager forwards loan messages to the coordinator
    var transport: WatchLoanTransport? { resolver.resolve(WatchManager.self) as? WatchLoanTransport }

    private var sharedCGM: (CGMManager & PluginConfigurationSharing)? {
        guard let cgm = fetchGlucoseManager.cgmManager as? (CGMManager & PluginConfigurationSharing),
              cgm.isConfigurationSharingEnabled else { return nil }
        return cgm
    }

    /// Whether the watch can read the phone's CGM: shared, or able to be once the user turns sharing on.
    enum CGMSharing {
        case shared
        case sharingOff
        case unsupported
    }

    /// When the shared sensor stops giving readings, for the kits the watch can read (a G7's grace period included).
    private static func readingsEndAt(_ cgm: PluginConfigurationSharing) -> Date? {
        switch cgm {
        case let g7 as G7CGMManager: return g7.sensorEndsAt
        case let g6 as G6CGMManager: return g6.state.sensorExpirationDate
        default: return nil
        }
    }

    private var cgmSharing: CGMSharing {
        guard let cgm = fetchGlucoseManager.cgmManager as? PluginConfigurationSharing else { return .unsupported }
        return cgm.isConfigurationSharingEnabled ? .shared : .sharingOff
    }

    // MARK: Start

    func startRefusal() async -> LoanRefusal? {
        #if TRIO_ON_WATCH
            let override = (try? await activeAdjustments())?.override
            return Self.preconditionRefusal(
                dosingMode: settingsManager.settings.dosingMode,
                pump: pump,
                cgm: cgmSharing,
                kitScreenOpen: PumpConfig.isKitScreenOpen,
                indefiniteOverride: override.map { $0.endsAt == nil } ?? false,
                now: Date()
            )
        #else
            return .featureOff
        #endif
    }

    /// The phone's Start preconditions, in the order they are reported.
    static func preconditionRefusal(
        dosingMode: DosingMode,
        pump: WatchLoanPumpAdapter?,
        cgm: CGMSharing,
        kitScreenOpen: Bool,
        indefiniteOverride: Bool,
        now: Date
    ) -> LoanRefusal? {
        guard dosingMode == .closed else { return .notClosedLoop }
        guard let pump, cgm != .unsupported else { return .unsupportedDevice }
        guard cgm == .shared else { return .cgmNotShared }
        if kitScreenOpen { return .pumpScreenOpen }
        if pump.status.bolusState != .noBolus { return .bolusRunning }
        if pump.status.deliveryIsUncertain { return .deliveryUncertain }
        guard let reading = pump.deliveredUnits, now.timeIntervalSince(reading.at) < pumpStatusMaxAge else {
            return .pumpStatusStale
        }
        if indefiniteOverride { return .indefiniteOverride }
        return nil
    }

    func awaitPumpIdle() async {
        await apsManager.awaitPumpIdle()
    }

    // MARK: Snapshot

    func snapshot(
        requestID: UUID,
        epoch: Int64,
        expiresAt: Date,
        release: WatchLoanSnapshot.OdometerReading,
        pump: WatchLoanPumpAdapter
    ) async throws -> WatchLoanSnapshot {
        guard let cgm = sharedCGM else { throw WatchLoanHostError.noSharedCGM }
        let settings = settingsManager.settings
        let now = Date()
        // the hand-off cancelled the temp basal before the release
        let oref = try await openAPS.orefInputs(
            for: settings.dosingMode,
            currentTemp: TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: now),
            supportedBasalRates: pump.supportedBasalRates.map { Decimal($0).rounded(scale: 3) },
            shouldSmoothGlucose: settings.smoothGlucose
        )
        let adjustments = try await activeAdjustments()
        let appBuild = WatchLoanSnapshot.appBuild(Bundle.main.infoDictionary)

        var guardHistory: WatchLoanRemoteGuard.PhoneHistory?
        if remoteControlAccess() != nil { guardHistory = try await remoteGuardHistory() }
        return WatchLoanSnapshot(
            versions: WatchLoanSnapshot.Versions(
                schema: WatchLoanSnapshot.currentSchemaVersion,
                protocolVersion: WatchLoanEnvelope.currentProtocolVersion,
                appBuild: appBuild,
                pumpManager: pump.pluginIdentifier,
                pumpStateVersion: pump.rawState["version"] as? Int,
                cgmManager: cgm.pluginIdentifier,
                cgmStateVersion: cgm.rawState["version"] as? Int
            ),
            requestID: requestID,
            epoch: epoch,
            expiresAt: expiresAt,
            phoneTime: now,
            timeZoneIdentifier: TimeZone.current.identifier,
            oref: oref,
            overrideAtGrant: adjustments.override,
            tempTargetAtGrant: adjustments.tempTarget,
            bolusCalculator: WatchLoanSnapshot.BolusCalculatorSettings(
                units: settings.units,
                fraction: settings.overrideFactor,
                fattyMealFactor: settings.fattyMealFactor,
                sweetMealFactor: settings.sweetMealFactor,
                maxCarbs: settings.maxCarbs,
                supportedBolusVolumes: pump.supportedBolusVolumes,
                confirmBolus: settings.confirmBolus
            ),
            glucoseAlarms: GlucoseAlertsStore.shared.alerts,
            glucoseAlarmConfiguration: GlucoseAlertsStore.shared.configuration,
            pumpExport: try pump.exportedConfiguration(),
            cgmExport: try PropertyListSerialization.data(
                fromPropertyList: cgm.exportConfiguration().rawValue,
                format: .binary,
                options: 0
            ),
            deliveryPulseUnits: pump.pulse,
            releaseReading: release,
            podEndsAt: pump.endsAt,
            sensorEndsAt: Self.readingsEndAt(cgm),
            smoothGlucose: settings.smoothGlucose,
            smoothingWindow: settings.smoothGlucose ? try await fetchGlucoseManager.smoothingWindow() : [],
            smootherState: settings.smoothGlucose ? BaseFetchGlucoseManager.smootherState() : nil,
            tempTargetPresets: try await tempTargetPresets(),
            overridePresets: try await overridePresets(),
            nightscout: nightscoutAccess(settings),
            remoteControl: remoteControlAccess(),
            remoteGuardHistory: guardHistory
        )
    }

    /// As the phone's remote treatment guard reads them (`TrioRemoteControl.treatmentGuardRejection`).
    private func remoteGuardHistory() async throws -> WatchLoanRemoteGuard.PhoneHistory {
        let now = Date()
        let since = now.addingTimeInterval(-RemoteTreatmentGuard.lookback)
        let objectIds = NightscoutObjectIdStore.shared.snapshot()
        let boluses = try await TrioRemoteControl.fetchTreatmentGuardBoluses(
            since: since,
            objectIds: objectIds,
            context: makeContext()
        )
        let carbs = try await TrioRemoteControl.fetchTreatmentGuardCarbEntries(
            since: since,
            objectIds: objectIds,
            context: makeContext()
        )
        func item(_ candidate: RemoteTreatmentGuard.Candidate) -> WatchLoanRemoteGuard.PhoneHistory.Item {
            .init(date: candidate.date, amount: candidate.amount, nightscoutId: candidate.nightscoutId, createdAt: candidate.createdAt)
        }
        // with the pump's bolus in progress and the remote bolus not in the history yet, as the phone's guard counts them
        let remote = TrioApp.resolver.resolve(TrioRemoteControl.self)
        let bolusCandidates = RemoteTreatmentGuard.bolusCandidates(
            stored: boluses,
            pumpBolusInProgress: remote?.pumpBolusInProgress(),
            pendingRemoteBolus: remote?.pendingRemoteBolus,
            now: now
        )
        return WatchLoanRemoteGuard.PhoneHistory(
            boluses: bolusCandidates.map(item),
            carbs: carbs.map(item),
            markerRuleStart: objectIds.firstRecordedAt,
            isUploadEnabled: settingsManager.settings.isUploadEnabled,
            takenAt: now
        )
    }

    /// Remote control's shared secret when remote control is on: the watch opens with it the commands LoopFollow sends
    /// straight to it while it holds the pump.
    private func remoteControlAccess() -> WatchLoanSnapshot.RemoteControlAccess? {
        guard UserDefaults.standard.bool(forKey: "isTrioRemoteControlEnabled"),
              let secret = UserDefaults.standard.string(forKey: "trioRemoteControlSharedSecret"), !secret.isEmpty
        else { return nil }
        return WatchLoanSnapshot.RemoteControlAccess(sharedSecret: secret)
    }

    /// The watch uploads to Nightscout itself while it holds the pump, when this phone uploads: the site and the SHA-1
    /// of the API secret, as the watch's own reading upload gets them (`AppleWatchManager.watchNightscoutCredentials`).
    private func nightscoutAccess(_ settings: TrioSettings) -> WatchLoanSnapshot.NightscoutAccess? {
        guard settings.isUploadEnabled,
              let urlString = keychain.getValue(String.self, forKey: NightscoutConfig.Config.urlKey),
              let url = URL(string: urlString), url.host != nil,
              let secret = keychain.getValue(String.self, forKey: NightscoutConfig.Config.secretKey), !secret.isEmpty
        else { return nil }
        let hash = Insecure.SHA1.hash(data: Data(secret.utf8)).map { String(format: "%02hhx", $0) }.joined()
        return WatchLoanSnapshot.NightscoutAccess(url: url, secretHash: hash, uploadGlucose: settings.uploadGlucose)
    }

    private func overridePresets() async throws -> [WatchLoanSnapshot.OverridePreset] {
        let ids = try await overrideStorage.fetchForOverridePresets()
        let context = makeContext()
        return try await context.perform {
            try ids.compactMap { try context.existingObject(with: $0) as? OverrideStored }.compactMap { preset in
                guard let id = preset.id, let name = preset.name else { return nil }
                return WatchLoanSnapshot.OverridePreset(
                    id: id,
                    name: name,
                    state: OrefInputs.OverrideState(preset),
                    indefinite: preset.indefinite,
                    duration: preset.duration?.decimalValue
                )
            }
        }
    }

    private func tempTargetPresets() async throws -> [WatchLoanSnapshot.TempTargetPreset] {
        let ids = try await tempTargetStorage.fetchForTempTargetPresets()
        let context = makeContext()
        return try await context.perform {
            try ids.compactMap { try context.existingObject(with: $0) as? TempTargetStored }.compactMap { preset in
                guard let id = preset.id?.uuidString, let name = preset.name, let target = preset.target?.decimalValue else {
                    return nil
                }
                return WatchLoanSnapshot.TempTargetPreset(
                    id: id,
                    name: name,
                    target: target,
                    duration: preset.duration?.decimalValue ?? 0,
                    halfBasalTarget: preset.halfBasalTarget?.decimalValue
                )
            }
        }
    }

    func startFacts() async -> WatchLoanStartFacts {
        let adjustments = try? await activeAdjustments()
        return WatchLoanStartFacts(
            override: adjustments?.override,
            tempTarget: adjustments?.tempTarget,
            podEndsAt: pump?.endsAt,
            sensorEndsAt: sharedCGM.flatMap(Self.readingsEndAt),
            pumpKind: pumpKind
        )
    }

    private func activeAdjustments() async throws
        -> (override: WatchLoanSnapshot.Adjustment?, tempTarget: WatchLoanSnapshot.Adjustment?)
    {
        let context = makeContext()
        context.name = "watchLoanAdjustments"
        let openAPS = openAPS
        return try await context.perform {
            let override = try openAPS.fetchActiveOverrides(on: context).first.flatMap { override in
                override.date.map { start in
                    WatchLoanSnapshot.Adjustment(
                        name: override.name,
                        startedAt: start,
                        endsAt: override.indefinite ? nil : start
                            .addingTimeInterval(TimeInterval(minutes: override.duration?.doubleValue ?? 0))
                    )
                }
            }
            let tempTarget = try openAPS.fetchActiveTempTargets(on: context).first.flatMap { tempTarget in
                tempTarget.date.map { start in
                    WatchLoanSnapshot.Adjustment(
                        name: tempTarget.name,
                        startedAt: start,
                        endsAt: start.addingTimeInterval(TimeInterval(minutes: tempTarget.duration?.doubleValue ?? 0))
                    )
                }
            }
            return (override, tempTarget)
        }
    }

    // MARK: Records

    func merge(_ batch: WatchLoanRecordBatch) async throws {
        // the watch booked these doses for unconfirmed commands; the kit's own records in this batch replace them
        let replaced = batch.pumpEvents.compactMap(\.replacesSyncIdentifier)
        if !replaced.isEmpty {
            let uploadedIDs = try await pumpHistoryStorage.deletePumpEvents(syncIdentifiers: replaced)
            info(.watch, "\(replaced.count) watch booking(s) replaced by the pump's own record")
            // the watch may have uploaded a booking itself, under its sync identifier, before this phone did
            if let nightscoutManager = resolver.resolve(NightscoutManager.self) {
                for id in Set(uploadedIDs + replaced) { await nightscoutManager.deleteInsulin(withID: id) }
            }
        }
        let pumpEvents = batch.storablePumpEvents
        if pumpEvents.count < batch.pumpEvents.count {
            warning(.watch, "\(batch.pumpEvents.count - pumpEvents.count) unfinished or unidentified watch doses not stored")
        }
        if !pumpEvents.isEmpty {
            // finalized rows are never purged by the phone driver's pending report; stored under the pod's sync
            // identifier, the id the watch uploads them with, so Nightscout keeps one entry per dose
            try await pumpHistoryStorage.storePumpEvents(
                pumpEvents,
                replacePendingEvents: false,
                coveredSince: nil,
                idFromSyncIdentifier: true
            )
        }

        let carbs = try await carbsNotStored(batch.carbs)
        if !carbs.isEmpty {
            try await carbsStorage.storeCarbs(carbs, areFetchedFromRemote: false)
        }
        for id in batch.deletedCarbIDs {
            guard let objectID = try await carbObjectID(id) else { continue }
            do {
                _ = try await resolver.resolve(CarbEntryMutationService.self)?.deleteMeal(rootObjectID: objectID)
            } catch {
                warning(.storage, "Deleting a carb entry removed on Apple Watch failed", error: error)
            }
        }

        let glucose = try await glucoseNotStored(Self.storable(batch.glucose))
        if !glucose.isEmpty {
            try await glucoseStorage.storeGlucose(glucose)
        }

        try await storeTDDRows(batch.tddRows ?? [])

        if let smootherState = batch.smootherState {
            BaseFetchGlucoseManager.adoptSmootherState(smootherState)
        }

        await applyAdjustmentChanges(batch.adjustmentChanges ?? [])
    }

    private static let appliedAdjustmentChangesKey = "WatchLoan.appliedAdjustmentChanges"

    /// The watch's override and temp target changes, each applied once. Every batch carries the latest ones.
    private func applyAdjustmentChanges(_ changes: [WatchLoanAdjustmentChange]) async {
        var applied = UserDefaults.standard.stringArray(forKey: Self.appliedAdjustmentChangesKey) ?? []
        for change in changes.sorted(by: { $0.at < $1.at }) where !applied.contains(change.id.uuidString) {
            do {
                // at the time the watch made it: a batch can arrive long after
                switch (change.kind, change.presetID) {
                case (.override, nil):
                    try await adjustmentManager.cancelOverride(source: .watch, waitForUpload: false, at: change.at)
                case (.tempTarget, nil):
                    try await adjustmentManager.cancelTempTarget(source: .watch, waitForUpload: false, at: change.at)
                case let (.override, presetID?):
                    try await adjustmentManager.activateOverride(
                        .presetID(presetID),
                        source: .watch,
                        waitForUpload: false,
                        at: change.at
                    )
                case let (.tempTarget, presetID?):
                    try await adjustmentManager.activateTempTarget(
                        .presetID(presetID),
                        source: .watch,
                        waitForUpload: false,
                        at: change.at
                    )
                }
            } catch AdjustmentError.nothingActive {
                debug(.watch, "Apple Watch \(change.kind.rawValue) stop: nothing was running here")
                applied.append(change.id.uuidString)
                continue
            } catch {
                warning(.watch, "Applying an Apple Watch \(change.kind.rawValue) change failed", error: error)
                continue
            }
            info(.watch, "Apple Watch \(change.kind.rawValue) change applied: \(change.presetName ?? "stop")")
            applied.append(change.id.uuidString)
        }
        UserDefaults.standard.set(Array(applied.suffix(50)), forKey: Self.appliedAdjustmentChangesKey)
    }

    private func carbsNotStored(_ carbs: [CarbsEntry]) async throws -> [CarbsEntry] {
        let ids = carbs.compactMap { $0.id.flatMap(UUID.init(uuidString:)) }
        guard !ids.isEmpty else { return carbs }
        let context = makeContext()
        let stored: Set<UUID> = try await context.perform {
            let request = CarbEntryStored.fetchRequest() as NSFetchRequest<CarbEntryStored>
            request.predicate = NSPredicate(format: "id IN %@", ids)
            return Set(try context.fetch(request).compactMap(\.id))
        }
        return carbs.filter { entry in entry.id.flatMap(UUID.init(uuidString:)).map { !stored.contains($0) } ?? true }
    }

    private func carbObjectID(_ id: String) async throws -> NSManagedObjectID? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let context = makeContext()
        return try await context.perform {
            let request = CarbEntryStored.fetchRequest() as NSFetchRequest<CarbEntryStored>
            request.predicate = NSPredicate(format: "id == %@", uuid as CVarArg)
            return try context.fetch(request).first?.objectID
        }
    }

    /// The watch sends CGM readings with only `sgv` set, but the glucose store reads `glucose` and stores a missing
    /// value as 0.
    static func storable(_ glucose: [BloodGlucose]) -> [BloodGlucose] {
        glucose.compactMap { reading in
            guard let value = reading.glucose ?? reading.sgv, value > 0 else { return nil }
            var reading = reading
            reading.glucose = value
            return reading
        }
    }

    /// The phone reads the same sensor: keep only readings it has nothing for within the glucose filter time.
    private func glucoseNotStored(_ glucose: [BloodGlucose]) async throws -> [BloodGlucose] {
        let dates = glucose.map(\.dateString)
        guard let first = dates.min(), let last = dates.max() else { return [] }
        let window = Self.glucoseFilterTime
        let context = makeContext()
        let stored: [Date] = try await context.perform {
            let request = GlucoseStored.fetchRequest() as NSFetchRequest<GlucoseStored>
            request.predicate = NSPredicate(
                format: "date >= %@ AND date <= %@",
                first.addingTimeInterval(-window) as NSDate,
                last.addingTimeInterval(window) as NSDate
            )
            return try context.fetch(request).compactMap(\.date)
        }
        return glucose.filter { reading in !stored.contains { abs($0.timeIntervalSince(reading.dateString)) < window } }
    }

    /// The watch's loops stored a TDD row each, as the phone's own loops do; without them the phone's history has a
    /// hole for every loan, and Dynamic ISF switches off once the last 7 days hold too few rows.
    private func storeTDDRows(_ rows: [OrefInputs.TDDRow]) async throws {
        let dated = rows.compactMap { row -> (date: Date, total: Decimal)? in
            guard let date = row.date, let total = row.total else { return nil }
            return (date, total)
        }
        guard let first = dated.map(\.date).min(), let last = dated.map(\.date).max() else { return }
        let context = makeContext()
        try await context.perform {
            let request = TDDStored.fetchRequest() as NSFetchRequest<TDDStored>
            request.predicate = NSPredicate(
                format: "date >= %@ AND date <= %@",
                first.addingTimeInterval(-1) as NSDate,
                last.addingTimeInterval(1) as NSDate
            )
            var known = try context.fetch(request).compactMap(\.date)
            for row in dated where !known.contains(where: { abs($0.timeIntervalSince(row.date)) < 1 }) {
                let stored = TDDStored(context: context)
                stored.id = UUID()
                stored.date = row.date
                stored.total = NSDecimalNumber(decimal: row.total)
                // the watch sends the total its loop used; the parts and the average aren't known here
                stored.bolus = nil
                stored.tempBasal = nil
                stored.scheduledBasal = nil
                stored.weightedAverage = nil
                known.append(row.date)
            }
            if context.hasChanges { try context.save() }
        }
    }

    // MARK: Audit

    func bookedEvents(since date: Date) async throws -> [PumpHistoryEvent] {
        try await pumpHistoryStorage.getPumpHistory(since: date)
    }

    func replaceAuditBolus(id: String, units: Double, at date: Date) async throws {
        let uploadedID = try await pumpHistoryStorage.replaceTaggedBolus(
            id: id,
            amount: Decimal(units).rounded(scale: 2),
            timestamp: date
        )
        if let uploadedID, let nightscoutManager = resolver.resolve(NightscoutManager.self) {
            await nightscoutManager.deleteInsulin(withID: uploadedID)
        }
    }

    func basalProfile() async -> [BasalProfileEntry] {
        await fileStorage.retrieveAsync(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []
    }

    // MARK: Alarms and alerts

    private static let managerIdentifier = "trio.watchloan"
    /// No record batch from the watch for this long while it holds the pump: notify, then repeat.
    static let watchSilenceMinutes = [30, 60, 90]
    static let watchSilenceCriticalMinutes = 120

    private static func silenceID(_ minutes: Int) -> Alert.Identifier {
        Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: "noWatchUpdates.\(minutes)")
    }

    func setAlarm(_ alarm: LoanAlarm, armed: Bool, anchor: Date) {
        switch alarm {
        case .phoneNotLooping:
            notLoopingMonitor.setArmed(armed, since: anchor)
        case .phoneNoWatchUpdates:
            let steps = Self.watchSilenceMinutes + [Self.watchSilenceCriticalMinutes]
            steps.forEach { trioAlertManager.retractAlert(identifier: Self.silenceID($0)) }
            silenceAnchor = armed ? anchor : nil
            guard armed else { return }
            for minutes in steps {
                let remaining = anchor.addingTimeInterval(TimeInterval(minutes * 60)).timeIntervalSinceNow
                guard remaining > 0 else { continue }
                let content = Alert.Content(
                    title: String(localized: "No updates from Apple Watch"),
                    body: String(localized: "No update from Trio on Watch for \(minutes) min. Check your watch."),
                    acknowledgeActionButtonLabel: String(localized: "OK")
                )
                trioAlertManager.issueAlert(Alert(
                    identifier: Self.silenceID(minutes),
                    foregroundContent: content,
                    backgroundContent: content,
                    trigger: .delayed(interval: remaining),
                    interruptionLevel: minutes >= Self.watchSilenceCriticalMinutes ? .critical : .timeSensitive,
                    sound: .sound(name: "honk.caf")
                ))
            }
        case .watchNotLooping:
            break
        }
    }

    func alert(_ alert: LoanAlert) {
        guard let (title, body) = Self.content(for: alert, kind: pumpKind) else { return }
        issue(alertIdentifier: "\(alert)", title: title, body: body)
    }

    func requestNotDone(title: String, body: String) {
        issue(alertIdentifier: "watchRequestNotDone", title: title, body: body)
    }

    func auditNotice(units: Double, isShortfall: Bool) {
        let number = Decimal(units).formatted(.insulin)
        let amount = "\(number) \(HKUnit.internationalUnit().localizedShortUnitString)"
        if isShortfall {
            issue(
                alertIdentifier: "auditShortfall",
                title: String(localized: "Check Your Insulin History"),
                body: pumpKind.text(
                    pod: String(
                        localized: "Trio on Watch recorded \(amount) more insulin than your pod reports delivering. Insulin on board may read high for a while."
                    ),
                    patch: String(
                        localized: "Trio on Watch recorded \(amount) more insulin than your patch reports delivering. Insulin on board may read high for a while."
                    ),
                    pump: String(
                        localized: "Trio on Watch recorded \(amount) more insulin than your pump reports delivering. Insulin on board may read high for a while."
                    )
                )
            )
        } else {
            issue(
                alertIdentifier: "auditExcess",
                title: String(localized: "Insulin Added to History"),
                body: pumpKind.text(
                    pod: String(
                        localized: "Your pod delivered \(amount) that Trio on Watch didn't record. Trio counts it as insulin on board, so insulin on board may read high for a while."
                    ),
                    patch: String(
                        localized: "Your patch delivered \(amount) that Trio on Watch didn't record. Trio counts it as insulin on board, so insulin on board may read high for a while."
                    ),
                    pump: String(
                        localized: "Your pump delivered \(amount) that Trio on Watch didn't record. Trio counts it as insulin on board, so insulin on board may read high for a while."
                    )
                )
            )
        }
    }

    private func issue(alertIdentifier: String, title: String, body: String) {
        let content = Alert.Content(title: title, body: body, acknowledgeActionButtonLabel: String(localized: "OK"))
        trioAlertManager.issueAlert(Alert(
            identifier: Alert.Identifier(managerIdentifier: Self.managerIdentifier, alertIdentifier: alertIdentifier),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: .timeSensitive
        ))
    }

    private static let pumpFailSafe =
        String(
            localized: "Your pump keeps running the last temp basal until it ends (at most 2 hours), then your scheduled basal."
        )

    /// Phone alerts only; the watch's are its own.
    /// The phone's pump is a Medtrum patch: the texts say "patch", not "pod".
    private var pumpKind: WatchLoanPumpKind {
        WatchLoanPumpKind(pluginIdentifier: deviceDataManager.pumpManager?.pluginIdentifier)
    }

    static func content(for alert: LoanAlert, kind: WatchLoanPumpKind = .pod) -> (title: String, body: String)? {
        switch alert {
        case .watchDidNotConfirm:
            return (
                String(localized: "Apple Watch Didn't Confirm"),
                String(localized: "Open Trio to check, or take back your pump.")
            )
        case .startDidNotFinish:
            return (
                String(localized: "Trio on Watch Didn't Start"),
                String(localized: "Trio closed while starting Trio on Watch. Open Trio to check, or take back your pump.")
            )
        case .takeBackPodUnreachable:
            return (
                String(localized: "Can't Reach Your Pump"),
                kind.text(
                    pod: String(localized: "Keep your iPhone close to your pod. Nothing is giving insulin automatically."),
                    patch: String(localized: "Keep your iPhone close to your patch. Nothing is giving insulin automatically."),
                    pump: String(localized: "Keep your iPhone close to your pump. Nothing is giving insulin automatically.")
                ) + " " +
                    pumpFailSafe
            )
        case .takeBackUseEnd:
            return (
                String(localized: "Apple Watch Is in Control"),
                String(localized: "End Trio on Watch on your watch, so your history comes back first.")
            )
        case .watchStopped:
            return (
                String(localized: "Trio on Watch Stopped"),
                String(localized: "Your watch stopped controlling your pump. Take back your pump on this iPhone.") + " " +
                    pumpFailSafe
            )
        case .watchContactedPodAfterTakeBack:
            return (
                kind.text(
                    pod: String(localized: "Apple Watch Contacted Your Pod"),
                    patch: String(localized: "Apple Watch Contacted Your Patch"),
                    pump: String(localized: "Apple Watch Contacted Your Pump")
                ),
                kind.text(
                    pod: String(
                        localized: "Apple Watch contacted your pod after you took it back. Trio counts any insulin it gave. Open Trio on your watch to stop it."
                    ),
                    patch: String(
                        localized: "Apple Watch contacted your patch after you took it back. Trio counts any insulin it gave. Open Trio on your watch to stop it."
                    ),
                    pump: String(
                        localized: "Apple Watch contacted your pump after you took it back. Trio counts any insulin it gave. Open Trio on your watch to stop it."
                    )
                )
            )
        case .unexpectedPodSession:
            return (
                kind.text(
                    pod: String(localized: "Another Device Used Your Pod"),
                    patch: String(localized: "Another Device Used Your Patch"),
                    pump: String(localized: "Another Device Used Your Pump")
                ),
                kind.text(
                    pod: String(localized: "iPhone stopped sending commands to your pod."),
                    patch: String(localized: "iPhone stopped sending commands to your patch."),
                    pump: String(localized: "iPhone stopped sending commands to your pump.")
                ) + " " + pumpFailSafe + " " +
                    kind.text(
                        pod: String(localized: "Open Trio to use the pod on this iPhone."),
                        patch: String(localized: "Open Trio to use the patch on this iPhone."),
                        pump: String(localized: "Open Trio to use the pump on this iPhone.")
                    )
            )
        case .podTakenOnThisPhone:
            return (
                kind.text(
                    pod: String(localized: "Pod in Use on This iPhone"),
                    patch: String(localized: "Patch in Use on This iPhone"),
                    pump: String(localized: "Pump in Use on This iPhone")
                ),
                kind.text(
                    pod: String(localized: "If another device still runs this pod, it stops when it next reaches your pod."),
                    patch: String(
                        localized: "If another device still runs this patch, stop Trio there: it may not notice right away."
                    ),
                    pump: String(
                        localized: "If another device still runs this pump, stop Trio there: it may not notice right away."
                    )
                )
            )
        case .loanStateUnreadable:
            return (
                String(localized: "Trio stopped sending pump commands"),
                String(
                    localized: "Trio couldn't read which device controls your pump. Your pump finishes any running temp basal and then follows its basal schedule."
                )
            )
        case .podTotalUnreliable:
            return (
                kind.text(
                    pod: String(localized: "Pod Total Not Checked"),
                    patch: String(localized: "Patch Total Not Checked"),
                    pump: String(localized: "Pump Total Not Checked")
                ),
                kind.text(
                    pod: String(
                        localized: "Trio couldn't check your pod's delivered insulin against your history, so it added nothing. Insulin on board may read too low. Check your insulin history."
                    ),
                    patch: String(
                        localized: "Trio couldn't check your patch's delivered insulin against your history, so it added nothing. Insulin on board may read too low. Check your insulin history."
                    ),
                    pump: String(
                        localized: "Trio couldn't check your pump's delivered insulin against your history, so it added nothing. Insulin on board may read too low. Check your insulin history."
                    )
                )
            )
        case .endRefused,
             .phoneDidNotAnswer,
             .podUnreachable,
             .startRefused,
             .stopped:
            return nil
        }
    }

    func didReturnHome() {
        deviceDataManager.resyncPumpAfterTakeBack()
        // loop now instead of at the next reading, so the loop age doesn't count the time the watch had the pump
        info(.loop, "Loop requested after taking the pump back from Apple Watch")
        deviceDataManager.recommendsLoop.send()
    }

    func onForeignPodSession(_ action: @escaping () -> Void) {
        deviceDataManager.foreignPodSession
            .sink { _ in action() }
            .store(in: &subscriptions)
    }

    func onGlucoseStored(_ action: @escaping () -> Void) {
        glucoseStorage.updatePublisher
            .sink { _ in action() }
            .store(in: &subscriptions)
    }

    func recentGlucose() async -> [BloodGlucose] {
        let since = Date().addingTimeInterval(-20 * 60)
        do {
            return try await glucoseStorage.getGlucoseForAlgorithm(shouldSmoothGlucose: false, fetchHours: 1)
                // sensor readings only: a manual BG isn't a reading the watch loops on
                .filter { $0.dateString >= since && $0.sgv != nil }
        } catch {
            warning(.watch, "Reading the phone's glucose for the watch failed", error: error)
            return []
        }
    }
}

enum WatchLoanHostError: Error {
    case noSharedCGM
}

extension BaseWatchLoanPhoneHost: SnoozeObserver {
    /// A snooze clears pending non-critical notifications; re-arm from the same anchor, as `NotLoopingMonitor` does.
    func snoozeDidChange(_: Date) {
        guard let silenceAnchor else { return }
        setAlarm(.phoneNoWatchUpdates, armed: true, anchor: silenceAnchor)
    }
}

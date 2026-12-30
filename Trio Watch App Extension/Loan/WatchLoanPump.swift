import Foundation
import LoopKit
import MedtrumKit
import OmnipodKit

/// The pump the watch borrows: LoopKit's pump, hand-off and odometer APIs, and the kit's report of another
/// controller using the pod.
protocol LoanPump: PumpManager, ExclusiveDeviceControl, PumpDeliveryOdometer {
    /// After another controller used the pod, the kit runs no session at all.
    var refusesSessions: Bool { get }
    var foreignSessionDetectedAt: Date? { get }
    /// Reads the pod's status once its data is older than `age` (below `ensureCurrentPumpData`'s 6 minutes).
    func readStatusIfOlder(than age: TimeInterval, completion: @escaping (Date?) -> Void)
    /// Drops the pump's link now instead of after the kit's idle delay, for a wake that sends it nothing more.
    func releaseLink()
    /// Returns once the delegate has handled every call the kit made before now, such as booking a dose.
    func delegateCallsFinished() async
}

extension LoanPump {
    /// Kits that keep no idle link after a session (Medtrum connects on demand) have nothing to drop.
    func releaseLink() {}
}

extension OmniPumpManager: LoanPump {}
extension MedtrumPumpManager: LoanPump {}

/// Builds the one pump manager the watch keeps: once from the grant, afterwards only from its own saved state.
struct LoanPumpFactory {
    var adopt: (SharedPluginConfiguration, [String: Any]?) -> LoanPump?
    var restore: ([String: Any]) -> LoanPump?

    /// Saved with the kit's state so a relaunch rebuilds the same kit. States saved without it are Omnipod's.
    static let pluginKey = "trioLoanPlugin"

    /// An open Medtrum link wakes the watch app every few seconds until watchOS cuts its Bluetooth links.
    private static func onDemand(_ manager: MedtrumPumpManager?) -> MedtrumPumpManager? {
        manager?.setConnectsOnDemand(true)
        return manager
    }

    static func savedState(of pump: PumpManager) -> [String: Any] {
        var raw = pump.rawState
        raw[pluginKey] = pump.pluginIdentifier
        return raw
    }

    static let kits = LoanPumpFactory(
        adopt: { configuration, localState in
            switch configuration.managerIdentifier {
            case "Medtrum": return onDemand(MedtrumPumpManager(adopting: configuration, localState: localState))
            case "Omni": return OmniPumpManager(adopting: configuration, localState: localState)
            default: return nil
            }
        },
        restore: { raw in
            switch raw[pluginKey] as? String {
            case "Medtrum": return onDemand(MedtrumPumpManager(rawState: raw))
            default: return OmniPumpManager(rawState: raw)
            }
        }
    )
}

/// The kit's callbacks for the host, one at a time and in order. Kit state is saved before the callback returns.
final class WatchLoanPumpDelegate {
    weak var host: WatchLoanHost?
    private let files: WatchLoanFiles
    private let records: WatchLoanRecordStore
    private let now: () -> Date
    private let linkEvents = LinkEventClock()

    init(files: WatchLoanFiles, records: WatchLoanRecordStore, now: @escaping () -> Date) {
        self.files = files
        self.records = records
        self.now = now
    }

    // async keeps the file write off the main thread, from where MedtrumKit reports
    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) async {
        do {
            try files.savePlist(LoanPumpFactory.savedState(of: pumpManager), to: .pumpState)
        } catch {
            WatchLogger.shared.error(.pump, "Saving the pump state failed", error: error)
            Task { @MainActor [weak host] in host?.pumpStateNotSaved() }
        }
        guard let pump = pumpManager as? LoanPump else { return }
        let foreign = pump.refusesSessions || pump.foreignSessionDetectedAt != nil
        Task { @MainActor [weak host] in host?.pumpStateChanged(foreignSession: foreign) }
    }

    func pumpManager(
        _: PumpManager,
        hasNewPumpEvents events: [NewPumpEvent],
        lastReconciliation _: Date?,
        replacePendingEvents: Bool
    ) async throws {
        do {
            try records.storePumpEvents(events, replacePendingEvents: replacePendingEvents, at: now())
        } catch {
            WatchLogger.shared.error(.pump, "Storing pump events failed", error: error)
            throw error
        }
    }

    func deviceManagerControlDidBecomeReady(_ manager: DeviceManager) {
        WatchLogger.shared.info(.pump, "Pump answered: control ready")
        guard let pump = manager as? LoanPump else { return }
        Task { @MainActor [weak host] in host?.pumpControlBecameReady(pump) }
    }

    func pumpManager(_: PumpManager, didError error: PumpManagerError) {
        WatchLogger.shared.warning(.pump, "Pump reported an error", error: error)
        Task { @MainActor [weak host] in host?.deviceError(error) }
    }

    func pumpManager(_: PumpManager, didUpdate status: PumpManagerStatus, oldStatus _: PumpManagerStatus) {
        if status.deliveryIsUncertain {
            WatchLogger.shared.warning(.pump, "Pump reports delivery uncertain")
        }
    }

    func pumpManagerBLEHeartbeatDidFire(_: PumpManager) {}
    func pumpManagerMustProvideBLEHeartbeat(_: PumpManager) -> Bool { false }
    func pumpManagerWantsDeletion(_: PumpManager) async {}
    func pumpManagerPumpWasReplaced(_: PumpManager) {}
    func pumpManager(_: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents _: Bool) {}
    func pumpManager(
        _: PumpManager,
        didReadReservoirValue units: Double,
        at date: Date
    ) async throws -> (newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool) {
        // the kit keeps the level in its own status; like the phone, the watch keeps no reservoir history
        (
            newValue: LoanReservoirValue(startDate: date, unitVolume: units),
            lastValue: nil,
            areStoredValuesContinuous: true
        )
    }

    func pumpManager(_: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) {
        WatchLogger.shared.info(.pump, "Pump clock adjusted by \(Int(adjustment)) s")
    }

    func pumpManager(
        _: PumpManager,
        didRequestBasalRateScheduleChange _: BasalRateSchedule
    ) async throws {
        // schedules are the phone's; the watch never changes them
        throw WatchLoanHostError.notStored
    }

    func startDateToFilterNewPumpEvents(for _: PumpManager) -> Date { now().addingTimeInterval(-WatchLoopPolicy.recordsRetention)
    }

    var detectedSystemTimeOffset: TimeInterval { 0 }
    var automaticDosingEnabled: Bool { true }
    var automatedTreatmentState: AutomatedTreatmentState? { nil }

    func deviceManager(
        _: DeviceManager,
        logEventForDeviceIdentifier _: String?,
        type: DeviceLogEntryType,
        message: String,
        completion: ((Error?) -> Void)?
    ) {
        WatchLogger.shared.debug(.pump, "Pump \(type): \(message)")
        if type == .connection { linkEvents.note("Pump", category: .pump) }
        // shortcut: matched on MedtrumKit's log lines, the only place it tells; use a kit callback if it gets one
        if message.contains("Disconnected during the connect sequence") {
            Task { @MainActor [weak host] in host?.notePumpLink(cut: true) }
        } else if message.hasSuffix("Connected to pump!") {
            Task { @MainActor [weak host] in host?.notePumpLink(cut: false) }
        }
        completion?(nil)
    }

    // The kit's own alerts reach the user as notifications.
    @MainActor func issueAlert(_ alert: Alert) async {
        await host?.issueKitAlert(alert)
    }

    @MainActor func retractAlert(identifier: Alert.Identifier) async {
        await host?.retractKitAlert(identifier)
    }

    func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}

/// Kept apart from the class: LoopKit's alert store protocol is on the main actor, and conforming at the class would put
/// every callback there, with its file writes.
extension WatchLoanPumpDelegate: PumpManagerDelegate {}

private struct LoanReservoirValue: ReservoirValue {
    let startDate: Date
    let unitVolume: Double
}

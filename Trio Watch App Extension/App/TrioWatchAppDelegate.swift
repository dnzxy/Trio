import WatchConnectivity
import WatchKit

/// The CGM wakes the app through Bluetooth; each wake is held long enough for the sensor's re-connect, which keeps the
/// process past the sensor's advertising tail.
final class TrioWatchAppDelegate: NSObject, WKApplicationDelegate {
    /// Kept, not just their identities: WatchKit can hand a task over again, and completing one twice crashes.
    private var completed: [WKRefreshBackgroundTask] = []
    private static let bluetoothHold: TimeInterval = 25
    /// A held task older than this is from an earlier wake.
    private static let wakeLength: TimeInterval = 60
    /// One task held per wake: WatchKit delivers one for every Bluetooth message, dozens a second while the sensor
    /// pairs. The rest are completed on arrival.
    private var heldBluetoothTask: WKRefreshBackgroundTask?
    private var heldSince: Date?

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        // not always on main: a Bluetooth task can arrive on CoreBluetooth's queue, and all below is main-only
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.handle(backgroundTasks) }
            return
        }
        // Trio on Watch's Nightscout uploads run in a background URLSession; its news wakes the app with these, which
        // are completed once the session has delivered it
        var backgroundTasks = backgroundTasks
        for case let task as WKURLSessionRefreshBackgroundTask in backgroundTasks {
            backgroundTasks.remove(task)
            // completed when the session is done, or at the latest when watchOS ends the time it gave
            task.expirationHandler = { [weak self, weak task] in
                let expire = { if let task { self?.complete(task) } }
                if Thread.isMainThread { expire() } else { DispatchQueue.main.sync(execute: expire) }
            }
            WatchLoanNightscoutUploader.shared.handleSessionEvents(task) { [weak self] in self?.complete(task) }
        }
        guard !backgroundTasks.isEmpty else { return }
        // while Trio on Watch reads the sensor, its wakes are held until the loop cycle they start has finished
        if WatchLoanRuntime.ownsSensor {
            WatchBackgroundTasks.shared.handle(backgroundTasks)
            return
        }
        for task in backgroundTasks {
            if task is WKApplicationRefreshBackgroundTask {
                // the CGM's acquisition backstop (`WatchCGMHost`): a sensor connect still missing goes in now
                task.expirationHandler = { [weak self, weak task] in
                    let expire = { if let task { self?.complete(task) } }
                    if Thread.isMainThread { expire() } else { DispatchQueue.main.sync(execute: expire) }
                }
                WatchCGMHost.shared.recheckAcquisition()
                Task { @MainActor in
                    await WatchBackgroundRefresh.refresh(WatchState.shared)
                    self.complete(task)
                }
                continue
            }
            if task is WKWatchConnectivityRefreshBackgroundTask {
                Task { @MainActor in
                    await WatchBackgroundRefresh.settle(WatchState.shared)
                    self.complete(task)
                }
                continue
            }
            guard task is WKBluetoothAlertRefreshBackgroundTask else {
                complete(task)
                continue
            }
            if task === heldBluetoothTask { continue }
            if heldBluetoothTask != nil, let since = heldSince, Date().timeIntervalSince(since) < Self.wakeLength {
                complete(task)
                continue
            }
            heldBluetoothTask = task
            let since = Date()
            heldSince = since
            // the system may grant less than the hold: the task ends then, not later, and the grant is logged
            task.expirationHandler = { [weak self, weak task] in
                let expire = {
                    let granted = Date().timeIntervalSince(since)
                    WatchLogger.shared.debug(
                        .lifecycle,
                        String(format: "Bluetooth wake expired by the system after %.1f s", granted)
                    )
                    if let task { self?.release(task) }
                }
                if Thread.isMainThread { expire() } else { DispatchQueue.main.sync(execute: expire) }
            }
            // the sensor's own wake: its link callbacks drive acquisition, as in Loop's ExtensionDelegate
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bluetoothHold) { self.release(task) }
        }
    }

    /// Ends a held wake, by the hold or by the system's expiry, whichever comes first.
    private func release(_ task: WKRefreshBackgroundTask) {
        if heldBluetoothTask === task {
            heldBluetoothTask = nil
            heldSince = nil
        }
        complete(task)
    }

    private func complete(_ task: WKRefreshBackgroundTask) {
        guard !completed.contains(where: { $0 === task }) else { return }
        completed.append(task)
        if completed.count > 128 { completed.removeFirst(32) }
        task.setTaskCompletedWithSnapshot(false)
    }

    // MARK: - Remote commands sent straight to the watch (Trio on Watch)

    func applicationDidFinishLaunching() {
        #if TRIO_ON_WATCH
            // while it holds the pump, LoopFollow's commands come straight from the sender too, as pushes
            WKApplication.shared().registerForRemoteNotifications()
        #endif
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        // only its end, enough to tell a new token: logs get shared
        WatchLogger.shared.info(.connectivity, "Push token …\(token.suffix(6)) registered")
        WatchPushToken.sendToPhone(token)
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        WatchLogger.shared.warning(.connectivity, "Registering for remote commands failed", error: error)
    }

    func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (WKBackgroundFetchResult) -> Void
    ) {
        guard let encrypted = userInfo["encrypted_data"] as? String else { return completionHandler(.noData) }
        Task { @MainActor in
            guard let host = WatchLoanRuntime.host else {
                WatchLogger.shared.debug(.connectivity, "Remote command dropped: Trio on Watch is off in this build")
                return completionHandler(.noData)
            }
            // the wake lasts until the command is done and the sender has its answer
            await host.handleRemoteCommandPush(encrypted)
            completionHandler(.newData)
        }
    }
}

/// The watch's push token reaches the phone queued, whenever it is back, and again only when it changed.
/// WatchConnectivity may not be active yet this early in the launch: tried again a little later.
enum WatchPushToken {
    private static let sentKey = "TrioOnWatch.pushTokenSent"

    static func sendToPhone(_ token: String, attempt: Int = 1) {
        guard UserDefaults.standard.string(forKey: sentKey) != token else { return }
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated else {
            guard attempt < 10 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { sendToPhone(token, attempt: attempt + 1) }
            return
        }
        session.transferUserInfo([WatchMessageKeys.watchPushToken: token])
        UserDefaults.standard.set(token, forKey: sentKey)
        WatchLogger.shared.info(.connectivity, "Push token sent to the iPhone")
    }
}

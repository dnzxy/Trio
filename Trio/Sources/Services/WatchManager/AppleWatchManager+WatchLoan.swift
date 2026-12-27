import Foundation
import WatchConnectivity

extension BaseWatchManager: WatchLoanTransport {
    func forwardLoanPayload(_ payload: [String: Any]) {
        guard let coordinator = watchLoanCoordinator else { return }
        Task { await coordinator.receive(payload) }
    }

    /// The watch asks after a relaunch whether the loan it holds still stands.
    func answerLoanStatusQuery(_ replyHandler: @escaping ([String: Any]) -> Void) {
        guard let coordinator = watchLoanCoordinator else {
            warning(.watch, "Watch loan status query answered empty: no coordinator")
            return replyHandler([:])
        }
        let asked = Date()
        Task {
            let answer = await coordinator.statusAnswer()
            replyHandler(answer)
            let epoch = (answer[WatchLoanWireKey.phoneEpoch] as? NSNumber).map { "\($0.int64Value)" } ?? "none"
            info(.watch, "Watch loan status query answered in \(Int(Date().timeIntervalSince(asked) * 1000)) ms, epoch \(epoch)")
        }
    }

    /// The watch's Start screen asks for the pod, sensor and override facts before the user confirms.
    func answerStartFactsQuery(_ replyHandler: @escaping ([String: Any]) -> Void) {
        guard let coordinator = watchLoanCoordinator else { return replyHandler([:]) }
        Task {
            let facts = await coordinator.host.startFacts()
            guard let data = try? JSONEncoder().encode(facts) else { return replyHandler([:]) }
            replyHandler([WatchLoanStartFacts.replyKey: data])
        }
    }

    var isReachable: Bool { session?.isReachable ?? false }

    func sendLive(_ payload: [String: Any], failed: ((Error) -> Void)?) -> Bool {
        guard let session, session.activationState == .activated, session.isReachable else { return false }
        session.sendMessage(payload, replyHandler: nil) { error in
            warning(.watch, "Sending a watch loan message failed", error: error)
            failed?(error)
        }
        return true
    }

    func send(_ payload: [String: Any]) {
        guard let session, session.activationState == .activated else {
            warning(.watch, "Watch loan message not sent: no active watch session")
            return
        }
        guard session.isReachable else {
            session.transferUserInfo(payload)
            return
        }
        // the receiver drops duplicates, so a retry after a failed live send is safe
        session.sendMessage(payload, replyHandler: nil) { error in
            warning(.watch, "Sending a watch loan message failed; queued instead", error: error)
            session.transferUserInfo(payload)
        }
    }

    func sendUrgent(_ payload: [String: Any]) {
        guard let session, session.activationState == .activated else {
            warning(.watch, "Watch loan message not sent: no active watch session")
            return
        }
        // a complication transfer wakes the watch app; a plain one waits for its next wake
        let queue = {
            if session.isComplicationEnabled, session.remainingComplicationUserInfoTransfers > 0 {
                _ = session.transferCurrentComplicationUserInfo(payload)
            } else {
                _ = session.transferUserInfo(payload)
            }
        }
        guard session.isReachable else { return queue() }
        // the receiver drops duplicates, so a retry after a failed live send is safe
        session.sendMessage(payload, replyHandler: nil) { error in
            warning(.watch, "Sending a watch loan message failed; queued instead", error: error)
            queue()
        }
    }

    func cancelOutstandingLoanTransfers() {
        guard let session else { return }
        let loanTransfers = session.outstandingUserInfoTransfers.filter { transfer in
            WatchLoanWireKey.isLoanPayload(transfer.userInfo)
        }
        loanTransfers.forEach { $0.cancel() }
        if !loanTransfers.isEmpty { info(.watch, "Cancelled \(loanTransfers.count) queued watch loan messages") }
    }
}

// MARK: - Trio on Watch's push token

extension BaseWatchManager {
    private static let watchPushTokenKey = "TrioOnWatch.watchPushToken"

    /// Uploaded with this phone's own token (`NightscoutManager.uploadProfiles`), so LoopFollow sends a remote command
    /// straight to the watch too: while the watch holds the pump it may be away from this phone. Only in builds with
    /// Trio on Watch.
    static var watchPushToken: String? {
        #if TRIO_ON_WATCH
            return UserDefaults.standard.string(forKey: watchPushTokenKey).flatMap { $0.isEmpty ? nil : $0 }
        #else
            return nil
        #endif
    }

    static func storeWatchPushToken(_ token: String) {
        #if TRIO_ON_WATCH
            guard !token.isEmpty, UserDefaults.standard.string(forKey: watchPushTokenKey) != token else { return }
            UserDefaults.standard.set(token, forKey: watchPushTokenKey)
            info(.watch, "Apple Watch push token received; uploading it with the profile")
            Task { try? await TrioApp.resolver.resolve(NightscoutManager.self)?.uploadProfiles() }
        #endif
    }
}

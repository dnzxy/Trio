import Foundation
import Observation

/// A treatment or preset this iPhone sent to Apple Watch during Trio on Watch, and how far it got.
struct WatchRequest: Identifiable, Equatable {
    enum Stage: Equatable {
        case sending
        /// Still nothing from the watch after `slowAfter`.
        case slow
        case arrived
        case done
        /// The watch didn't do it; the text says why.
        case refused(String)
        /// It may have been done; the text says what to check.
        case unclear(String)
    }

    static let slowAfter: TimeInterval = 10
    static let doneShownFor: TimeInterval = 6

    let id = UUID()
    let treatment: WatchLoanTreatment
    /// Of the preset it starts or stops.
    var presetName: String?
    var stage: Stage = .sending

    var isRunning: Bool { stage == .sending || stage == .slow || stage == .arrived }

    /// Stays on screen until the user has seen it.
    var problem: String? {
        switch stage {
        case let .refused(text),
             let .unclear(text): return text
        case .arrived,
             .done,
             .sending,
             .slow: return nil
        }
    }

    /// The tab of Adjustments it belongs to.
    var adjustmentKind: WatchLoanAdjustmentChange.Kind? {
        switch treatment {
        case let .startAdjustment(kind, _): return kind
        case .cancelOverride: return .override
        case .cancelTempTarget: return .tempTarget
        case .bolus,
             .cancelBolus,
             .carbs,
             .externalInsulin,
             .resume,
             .suspend: return nil
        }
    }

    var title: String {
        switch treatment {
        case let .bolus(units, carbs):
            let insulin = units.formatted(.insulin) + String(localized: " U", comment: "Insulin unit")
            guard carbs > 0 else {
                return String(
                    localized: "Bolus: \(insulin)",
                    comment: "Request sent to Apple Watch; the value is insulin with unit"
                )
            }
            return String(
                localized: "Bolus: \(insulin), carbs: \(carbs.formatted()) g",
                comment: "Request sent to Apple Watch; the values are insulin with its unit and grams of carbs"
            )
        case let .carbs(grams, _):
            return String(localized: "Carbs: \(grams.formatted()) g", comment: "Request sent to Apple Watch; grams of carbs")
        case let .externalInsulin(units, carbs, _):
            let insulin = units.formatted(.insulin) + String(localized: " U", comment: "Insulin unit")
            guard carbs > 0 else {
                return String(
                    localized: "External insulin: \(insulin)",
                    comment: "Request sent to Apple Watch; the value is insulin with unit"
                )
            }
            return String(
                localized: "External insulin: \(insulin), carbs: \(carbs.formatted()) g",
                comment: "Request sent to Apple Watch; the values are insulin with its unit and grams of carbs"
            )
        case .startAdjustment:
            return String(localized: "Start \(presetName ?? "")", comment: "Request sent to Apple Watch; a preset's name")
        case .cancelOverride,
             .cancelTempTarget:
            return String(localized: "Stop \(presetName ?? "")", comment: "Request sent to Apple Watch; a preset's name")
        case .suspend: return String(localized: "Suspend insulin", comment: "Request sent to Apple Watch")
        case .resume: return String(localized: "Resume insulin", comment: "Request sent to Apple Watch")
        case .cancelBolus: return String(localized: "Stop bolus", comment: "Request sent to Apple Watch")
        }
    }

    var detail: String {
        switch stage {
        case .sending:
            return String(localized: "Sending to your watch…", comment: "Step of a request sent to Apple Watch")
        case .slow:
            return String(localized: "No answer yet. Open Trio on your watch.", comment: "Step of a request sent to Apple Watch")
        case .arrived:
            return String(localized: "Your watch has it and is working on it.", comment: "Step of a request sent to Apple Watch")
        case .done:
            switch treatment {
            case .bolus: return String(localized: "Your watch started the bolus.", comment: "A request to Apple Watch was done")
            case .carbs,
                 .externalInsulin: return String(localized: "Saved on your watch.", comment: "A request to Apple Watch was done")
            case .startAdjustment: return String(
                    localized: "Started on your watch.",
                    comment: "A request to Apple Watch was done"
                )
            case .cancelBolus,
                 .cancelOverride,
                 .cancelTempTarget: return String(
                    localized: "Stopped on your watch.",
                    comment: "A request to Apple Watch was done"
                )
            case .resume,
                 .suspend: return String(
                    localized: "Done on Apple Watch.",
                    comment: "Trio on Watch: a request from iPhone was done"
                )
            }
        case .refused:
            return String(localized: "Not done. Tap to see why.", comment: "Step of a request sent to Apple Watch")
        case .unclear:
            return String(localized: "Not confirmed. Tap for details.", comment: "Step of a request sent to Apple Watch")
        }
    }
}

/// Sends requests to the watch and keeps their progress, so no screen has to stay open or wait for the answer.
@MainActor @Observable final class WatchRequestCenter {
    typealias Result = WatchLoanCoordinator.TreatmentRelayResult
    /// The treatment, the key of the remote command it comes from (`WatchLoanTreatmentRequest.remoteCommandKey`), and
    /// what to call once the watch has it.
    typealias Relay = (WatchLoanTreatment, String?, @escaping @Sendable() -> Void) async -> Result

    private(set) var requests: [WatchRequest] = []
    @ObservationIgnored private let relay: Relay
    /// A request that needs the user, for when the app isn't in front.
    @ObservationIgnored private let onProblem: (WatchRequest) -> Void

    nonisolated init(relay: @escaping Relay, onProblem: @escaping (WatchRequest) -> Void) {
        self.relay = relay
        self.onProblem = onProblem
    }

    /// What Home shows: a problem first, then the newest request.
    var shown: WatchRequest? { problem ?? requests.last }
    var problem: WatchRequest? { requests.first { $0.problem != nil } }

    func latest(_ kind: WatchLoanAdjustmentChange.Kind) -> WatchRequest? {
        requests.last { $0.adjustmentKind == kind }
    }

    /// False while the watch still works on the same request, and on any insulin for a new dose: never two at once.
    func canSend(_ treatment: WatchLoanTreatment) -> Bool {
        !requests.contains { request in
            guard request.isRunning else { return false }
            if treatment.isInsulin, request.treatment.isInsulin { return true }
            return request.treatment == treatment
        }
    }

    /// Nil when the same request is still running: nothing was sent.
    /// - Parameter remoteCommandKey: for a remote command passed on to the watch (`TrioRemoteControl.relayToWatch`).
    @discardableResult func send(
        _ treatment: WatchLoanTreatment,
        presetName: String? = nil,
        remoteCommandKey: String? = nil
    ) async -> Result? {
        guard canSend(treatment) else { return nil }
        let request = WatchRequest(treatment: treatment, presetName: presetName)
        let id = request.id
        requests.removeAll { $0.stage == .done }
        requests.append(request)

        let slow = Task {
            try await Task.sleep(for: .seconds(WatchRequest.slowAfter))
            update(id) { if $0.stage == .sending { $0.stage = .slow } }
        }
        let result = await relay(treatment, remoteCommandKey) { [weak self] in
            Task { @MainActor in self?.update(id) { if $0.isRunning { $0.stage = .arrived } } }
        }
        slow.cancel()

        update(id) { $0.stage = Self.stage(for: result, of: treatment) }
        if result.isDone {
            Task {
                try? await Task.sleep(for: .seconds(WatchRequest.doneShownFor))
                dismiss(id)
            }
        } else if let failed = requests.first(where: { $0.id == id }) {
            onProblem(failed)
        }
        return result
    }

    /// For callers that can't wait long, such as Shortcuts. Nil when there is no answer yet; the request goes on.
    func send(_ treatment: WatchLoanTreatment, waitingUpTo seconds: Int) async -> Result? {
        var result: Result?
        Task { result = await send(treatment) }
        for _ in 0 ..< seconds * 4 where result == nil {
            try? await Task.sleep(for: .milliseconds(250))
        }
        return result
    }

    func dismiss(_ id: UUID) {
        requests.removeAll { $0.id == id }
    }

    private func update(_ id: UUID, _ change: (inout WatchRequest) -> Void) {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return }
        change(&requests[index])
    }

    static func stage(for result: Result, of treatment: WatchLoanTreatment) -> WatchRequest.Stage {
        switch result.plain {
        case .answered(.done): return .done
        case .answered(.refused),
             .notSent: return .refused(result.text(for: treatment))
        case .answered(.unconfirmed),
             .noAnswer: return .unclear(result.text(for: treatment))
        case .answered(.answeredSender),
             .answeredSender:
            // `plain` never gives these
            return .unclear(result.text(for: treatment))
        }
    }

    #if DEBUG
        /// Screenshot harness only.
        func show(_ request: WatchRequest) { requests = [request] }
    #endif
}

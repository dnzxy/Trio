import Foundation
import Testing

@testable import Trio

@MainActor @Suite("Requests sent to Apple Watch") struct WatchRequestCenterTests {
    /// Holds each relay open until the test answers it.
    private final class Watch: @unchecked Sendable {
        var sent: [WatchLoanTreatment] = []
        var arrived: (() -> Void)?
        var answer: CheckedContinuation<WatchLoanCoordinator.TreatmentRelayResult, Never>?
        var problems: [WatchRequest] = []
    }

    private func make(_ watch: Watch) -> WatchRequestCenter {
        WatchRequestCenter(
            relay: { treatment, _, arrived in
                await withCheckedContinuation { continuation in
                    watch.arrived = arrived
                    watch.sent.append(treatment)
                    watch.answer = continuation
                }
            },
            onProblem: { watch.problems.append($0) }
        )
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 400 where !condition() { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(condition())
    }

    @Test("Each step shows: sending, arrived, done") func steps() async throws {
        let watch = Watch()
        let center = make(watch)
        let send = Task { await center.send(.bolus(units: 1.5, carbs: 0)) }
        try await wait { watch.answer != nil }
        #expect(center.shown?.stage == .sending)
        watch.arrived?()
        try await wait { center.shown?.stage == .arrived }
        watch.answer?.resume(returning: .answered(.done))
        #expect(await send.value == .answered(.done))
        #expect(center.shown?.stage == .done)
        #expect(watch.problems.isEmpty)
    }

    @Test("No second bolus goes out while one has no answer; a stop still does") func oneBolusAtATime() async throws {
        let watch = Watch()
        let center = make(watch)
        let first = Task { await center.send(.bolus(units: 1, carbs: 0)) }
        try await wait { watch.answer != nil }
        #expect(await center.send(.bolus(units: 2, carbs: 10)) == nil)
        #expect(watch.sent == [.bolus(units: 1, carbs: 0)])
        #expect(center.canSend(.cancelOverride))
        #expect(!center.canSend(.externalInsulin(units: 2, carbs: 0, at: Date())))
        watch.answer?.resume(returning: .noAnswer)
        _ = await first.value
    }

    @Test("A Shortcut stops waiting, the request goes on") func shortWait() async throws {
        let watch = Watch()
        let center = make(watch)
        let external = WatchLoanTreatment.externalInsulin(units: 2, carbs: 0, at: Date())
        #expect(await center.send(external, waitingUpTo: 1) == nil)
        #expect(center.shown?.isRunning == true)
        watch.answer?.resume(returning: .noAnswer)
        try await wait { center.problem != nil }
        #expect(center.problem?.problem?.hasPrefix("Not confirmed") == true)
    }

    @Test("A refused or unconfirmed request stays until the user dismisses it", arguments: [
        WatchLoanCoordinator.TreatmentRelayResult.answered(.refused(reason: "Why")), .answered(.unconfirmed), .noAnswer, .notSent
    ]) func problemsStay(result: WatchLoanCoordinator.TreatmentRelayResult) async throws {
        let watch = Watch()
        let center = make(watch)
        let send = Task { await center.send(.bolus(units: 1, carbs: 0)) }
        try await wait { watch.answer != nil }
        watch.answer?.resume(returning: result)
        _ = await send.value
        let problem = try #require(center.problem)
        #expect(problem.problem == result.text(for: .bolus(units: 1, carbs: 0)))
        #expect(watch.problems.map(\.id) == [problem.id])
        center.dismiss(problem.id)
        #expect(center.shown == nil)
    }
}

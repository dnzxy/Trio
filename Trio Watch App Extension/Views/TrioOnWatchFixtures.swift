#if DEBUG
    import Foundation

    /// Screenshot harness: `-TrioOnWatchScreen <name>` shows one screen with a fixed status. UI only; the loan host
    /// and the pump are never touched. Debug builds only.
    struct TrioOnWatchFixture {
        enum Screen {
            case main
            case status
            case start(WatchLoanStartFacts?)
            case handOff(HandOffKind)
            case endConfirmation
            case bolus(Decimal, carbsSaved: Bool)
            case doses
            case history(TrioOnWatchHistoryView.Filter)
            case historyDetail(Int)
            case carbsSaved
            case adjustment
            case externalInsulin(ExternalStep)
        }

        enum ExternalStep {
            case amount
            case confirm
        }

        var screen: Screen
        var status: TrioOnWatchStatus
        /// Row or section id the status page scrolls to: "+pump" or "+actions" after the name.
        var scrollTo: String?
        /// The tethered main page with a fresh phone snapshot.
        var tetheredFresh = false
        /// Opens on the glucose chart page.
        var opensChart = false
        /// Scrubbed this many five-minute steps back on the chart page.
        var scrubSteps: Double?

        @MainActor static let current: TrioOnWatchFixture? = {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-TrioOnWatchScreen"), index + 1 < arguments.count else { return nil }
            let parts = arguments[index + 1].split(separator: "+").map(String.init)
            var fixture = named(parts[0], now: Date())
            fixture?.scrollTo = parts.dropFirst().first
            return fixture
        }()

        // swiftlint:disable:next function_body_length cyclomatic_complexity
        @MainActor static func named(_ name: String, now: Date) -> TrioOnWatchFixture? {
            func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
            func ahead(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3600) }

            var holding = TrioOnWatchStatus()
            holding.phase = .inControl
            holding.lastLoopAt = ago(2)
            holding.lastCycleAt = ago(2)
            holding.readings = [.init(date: ago(3), mgdl: 112), .init(date: ago(8), mgdl: 109)]
            holding.iob = 1.25
            holding.cob = 12
            holding.pumpLastContact = ago(2)
            holding.reservoir = 86
            holding.podEndsAt = ahead(27)
            holding.sensorEndsAt = ahead(52)
            holding.override = .init(name: "Exercise", endsAt: ahead(1.5))
            holding.recentDoses = [
                .init(date: ago(4), units: 1, isAutomatic: false, isUnconfirmed: true),
                .init(date: ago(35), units: 0.3, isAutomatic: true),
                .init(date: ago(95), units: 2.5, isAutomatic: false)
            ]

            holding.history = [
                .init(id: "w1", kind: .bolus, date: ago(9), amount: 3.5),
                .init(id: "w2", kind: .carbs, date: ago(10), amount: 45, fat: 12, protein: 20),
                .init(id: "w3", kind: .smb, date: ago(25), amount: 0.3),
                .init(id: "w4", kind: .tempBasal, date: ago(40), amount: 0.6, endsAt: ago(20)),
                .init(id: "w5", kind: .bolus, date: ago(70), amount: 1, delivery: .unconfirmed),
                .init(id: "p1", kind: .smb, date: ago(150), amount: 0.4, fromPhone: true),
                .init(id: "p2", kind: .tempBasal, date: ago(165), amount: 1.1, endsAt: ago(135), fromPhone: true),
                .init(id: "p3", kind: .bolus, date: ago(200), amount: 2, fromPhone: true),
                .init(id: "p4", kind: .carbs, date: ago(201), amount: 20, fromPhone: true)
            ]

            var idle = TrioOnWatchStatus()
            var stopped = holding
            stopped.phase = .stopped(.superseded)
            stopped.lastLoopAt = ago(14)

            let facts = WatchLoanStartFacts(
                override: .init(name: "Exercise", startedAt: ago(30), endsAt: ahead(1.5)),
                tempTarget: nil,
                podEndsAt: ahead(3.2),
                sensorEndsAt: ahead(52)
            )

            switch name {
            case "main-phone": return .init(screen: .main, status: idle)
            case "main-phone-fresh": return .init(screen: .main, status: idle, tetheredFresh: true)
            case "main-pod-stopped":
                holding.podFaulted = true
                return .init(screen: .main, status: holding)
            case "main-suspended":
                holding.insulinSuspended = true
                return .init(screen: .main, status: holding)
            case "main-pod-unreachable":
                holding.podUnreachable = true
                return .init(screen: .main, status: holding)
            case "main-bolus-paused":
                holding.insulinPaused = true
                return .init(screen: .main, status: holding)
            case "main-starting":
                idle.phase = .starting
                return .init(screen: .main, status: idle)
            case "main-in-control": return .init(screen: .main, status: holding)
            case "main-large-values":
                holding.iob = 12.34
                holding.cob = 123
                return .init(screen: .main, status: holding)
            case "external-amount": return .init(screen: .externalInsulin(.amount), status: holding)
            case "external-confirm": return .init(screen: .externalInsulin(.confirm), status: holding)
            case "chart-in-control",
                 "chart-scrub":
                holding.chartReadings = (0 ..< 36).map { index in
                    .init(date: ago(Double(35 - index) * 5), mgdl: Int(140 + 50 * sin(Double(index) / 6)))
                }
                holding.forecast = .init(start: now, lines: ["iob": (0 ..< 24).map { 150 + $0 * 4 }])
                holding.watchModeSince = ago(120)
                holding.treatmentMarkers = [
                    .init(date: ago(95), kind: .bolus, amount: 4.5), .init(date: ago(95), kind: .carbs, amount: 45),
                    .init(date: ago(50), kind: .smb, amount: 0.4), .init(date: ago(35), kind: .smb, amount: 0.2),
                    .init(date: ago(150), kind: .bolus, amount: 1), .init(date: ago(150), kind: .carbs, amount: 12)
                ]
                holding.iobCobHistory = (0 ..< 24).map { index in
                    .init(date: ago(Double(23 - index) * 5), iob: 2.5 - Double(index) * 0.08, cob: max(0, 40 - Double(index) * 2))
                }
                var fixture = TrioOnWatchFixture(screen: .main, status: holding)
                fixture.opensChart = true
                fixture.scrubSteps = name == "chart-scrub" ? 10 : nil
                return fixture
            case "main-no-loop-yet":
                holding.lastLoopAt = nil
                return .init(screen: .main, status: holding)
            case "main-loop-late":
                holding.lastLoopAt = ago(12)
                return .init(screen: .main, status: holding)
            case "main-ending":
                holding.phase = .ending
                return .init(screen: .main, status: holding)
            case "main-stopped": return .init(screen: .main, status: stopped)
            case "status-phone": return .init(screen: .status, status: idle)
            case "status-starting":
                idle.phase = .starting
                return .init(screen: .status, status: idle)
            case "status-waiting-reading":
                holding.phase = .waitingForReading
                holding.lastLoopAt = nil
                return .init(screen: .status, status: holding)
            case "status-in-control":
                holding.watchModeSince = ago(540)
                holding.tempBasalRate = 0.8
                holding.tempBasalEndsAt = ahead(0.3)
                return .init(screen: .status, status: holding)
            case "status-phone-away":
                holding.phoneReachable = false
                holding.battery = 0.22
                return .init(screen: .status, status: holding)
            case "status-pod-unreachable":
                holding.podUnreachable = true
                holding.lastCycleAt = ago(1)
                holding.lastLoopAt = ago(9)
                return .init(screen: .status, status: holding)
            case "status-suspended":
                holding.insulinSuspended = true
                return .init(screen: .status, status: holding)
            case "status-stopped": return .init(screen: .status, status: stopped)
            case "start-facts": return .init(screen: .start(facts), status: idle)
            case "start-indefinite-override":
                var indefinite = facts
                indefinite.override?.endsAt = nil
                return .init(screen: .start(indefinite), status: idle)
            case "start-no-answer": return .init(screen: .start(nil), status: idle)
            case "handoff-starting":
                idle.phase = .starting
                return .init(screen: .handOff(.start), status: idle)
            case "handoff-waiting-reading":
                holding.phase = .waitingForReading
                return .init(screen: .handOff(.start), status: holding)
            case "handoff-started": return .init(screen: .handOff(.start), status: holding)
            case "handoff-refused":
                idle.lastAlert = .startRefused(.indefiniteOverride)
                return .init(screen: .handOff(.start), status: idle)
            case "handoff-not-closed-loop":
                idle.lastAlert = .startRefused(.notClosedLoop)
                return .init(screen: .handOff(.start), status: idle)
            case "handoff-no-answer":
                idle.lastAlert = .phoneDidNotAnswer
                return .init(screen: .handOff(.start), status: idle)
            case "handoff-ending":
                holding.phase = .ending
                return .init(screen: .handOff(.end), status: holding)
            case "handoff-end-refused":
                holding.lastAlert = .endRefused(.bolusRunning)
                return .init(screen: .handOff(.end), status: holding)
            case "end-confirmation": return .init(screen: .endConfirmation, status: holding)
            case "bolus-sending":
                holding.bolus = .requested
                return .init(screen: .bolus(1, carbsSaved: false), status: holding)
            case "bolus-accepted":
                holding.bolus = .accepted
                return .init(screen: .bolus(1, carbsSaved: false), status: holding)
            case "bolus-delivering":
                holding.bolus = .delivering
                holding.bolusDelivery = WatchLoanBolusProgress(units: 2.5, delivered: 1.15, startedAt: ago(1))
                return .init(screen: .bolus(2.5, carbsSaved: false), status: holding)
            case "bolus-done":
                holding.bolus = .done
                return .init(screen: .bolus(1, carbsSaved: true), status: holding)
            case "bolus-cancelled":
                holding.bolus = .cancelled
                return .init(screen: .bolus(1, carbsSaved: false), status: holding)
            case "bolus-failed":
                holding.bolus = .failed(String(
                    localized: "This would go over your max IOB of \(TrioOnWatchRules.insulin(5)).",
                    comment: "Watch bolus refusal; the value is an amount of insulin with its unit"
                ))
                return .init(screen: .bolus(2, carbsSaved: false), status: holding)
            case "bolus-confirm":
                holding.bolus = .needsConfirmation(String(
                    localized: "This would go over your max IOB of \(TrioOnWatchRules.insulin(5)).",
                    comment: "Watch bolus refusal; the value is an amount of insulin with its unit"
                ))
                return .init(screen: .bolus(2, carbsSaved: false), status: holding)
            case "bolus-uncertain":
                holding.bolus = .uncertain
                return .init(screen: .bolus(1, carbsSaved: true), status: holding)
            case "recent-doses": return .init(screen: .doses, status: holding)
            case "history":
                holding.tempBasalRate = 0.8
                holding.tempBasalEndsAt = ahead(0.3)
                return .init(screen: .history(.all), status: holding)
            case "history-insulin":
                holding.tempBasalRate = 0.8
                holding.tempBasalEndsAt = ahead(0.3)
                return .init(screen: .history(.insulin), status: holding)
            case "history-meals": return .init(screen: .history(.meals), status: holding)
            case "history-meal-detail": return .init(screen: .historyDetail(1), status: holding)
            case "history-detail": return .init(screen: .historyDetail(0), status: holding)
            case "history-unconfirmed": return .init(screen: .historyDetail(4), status: holding)
            case "carbs-saved": return .init(screen: .carbsSaved, status: holding)
            case "override-sheet": return .init(screen: .adjustment, status: holding)
            default: return nil
            }
        }
    }
#endif

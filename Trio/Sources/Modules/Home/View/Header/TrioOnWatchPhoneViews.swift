import SwiftUI
import UIKit

/// P1: replaces the loop ring while the phone isn't in control. Symbol, word and age; colour only adds to them.
struct TrioOnWatchPill: View {
    let pill: TrioOnWatchPhoneStatus.Pill

    var body: some View {
        // at large text the glyph carries "Watch"; the age must not be cut (G-M11)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                Image(systemName: pill.symbol)
                Text(pill.text).lineLimit(1)
            }
            HStack(spacing: 4) {
                Image(systemName: pill.symbol)
                Text(pill.compactText).lineLimit(1).minimumScaleFactor(0.6)
            }
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(pill.tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().strokeBorder(pill.tint, lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(pill.accessibilityLabel))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text(String(localized: "Opens Trio on Watch details", comment: "Accessibility hint")))
    }
}

/// P4: why an action is off while Apple Watch is in control.
struct TrioOnWatchBlockedNote: View {
    let message: String

    var body: some View {
        Section {
            Label {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "applewatch").foregroundStyle(Color.tabBar)
            }
            .font(.subheadline)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Color.tabBar.opacity(0.15))
        }
    }

    static var treatments: String {
        String(
            localized: "Your watch is in control. It gives the insulin and saves the carbs.",
            comment: "Note on Treatments during Trio on Watch"
        )
    }

    static var adjustments: String {
        String(
            localized: "Your watch is in control. You can start or stop presets, but not edit them.",
            comment: "Note on Adjustments during Trio on Watch"
        )
    }

    static var settings: String {
        String(
            localized: "Your watch is in control. Changes here reach it after you end Trio on Watch.",
            comment: "Blocked note on the Settings root"
        )
    }
}

/// How far a request sent to Apple Watch got: spinner, checkmark or warning.
struct WatchRequestStageIcon: View {
    let stage: WatchRequest.Stage

    var body: some View {
        switch stage {
        case .arrived,
             .sending,
             .slow:
            ProgressView()
        case .done:
            Image(systemName: "checkmark.circle.fill").imageScale(.large).fontWeight(.bold).foregroundStyle(Color.green)
        case .refused,
             .unclear:
            Image(systemName: "exclamationmark.triangle.fill").imageScale(.large).foregroundStyle(Color.orange)
        }
    }
}

/// A request sent to Apple Watch and its current step, on Home and in Adjustments.
struct WatchRequestRow: View {
    let request: WatchRequest

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "applewatch").font(.system(size: 20)).foregroundStyle(Color.tabBar)
            VStack(alignment: .leading, spacing: 1) {
                Text(request.title).font(.subheadline).fontWeight(.semibold).lineLimit(1)
                Text(request.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            WatchRequestStageIcon(stage: request.stage)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(request.title))
        .accessibilityValue(Text(request.detail))
        .animation(.easeInOut(duration: 0.2), value: request.stage)
    }
}

extension WatchLoanCoordinator.TreatmentRelayResult {
    func text(for treatment: WatchLoanTreatment) -> String {
        switch plain {
        case .notSent:
            return String(
                localized: "Apple Watch is not in control. Nothing was sent.",
                comment: "Trio on Watch: a request from iPhone was not sent"
            )
        case .answered(.done):
            return String(localized: "Done on Apple Watch.", comment: "Trio on Watch: a request from iPhone was done")
        case let .answered(.refused(reason)):
            return reason
        case .answered(.unconfirmed):
            return String(
                localized: "The pump did not confirm. Check recent doses on your watch before trying again.",
                comment: "Trio on Watch: the pump did not confirm a request from iPhone"
            )
        case .noAnswer where treatment.isLiveOnly || treatment.isInsulin || treatment.lifetime != nil:
            return String(
                localized: "Not confirmed yet. Check your watch before trying again.",
                comment: "Trio on Watch: no answer to a bolus, a preset, suspend or resume from iPhone"
            )
        case .noAnswer:
            return String(
                localized: "Sent. Your watch will apply it when it can be reached.",
                comment: "Trio on Watch: no answer yet to a queued request from iPhone"
            )
        case .answered(.answeredSender),
             .answeredSender:
            // `plain` never gives these
            return String(localized: "Done on Apple Watch.", comment: "Trio on Watch: a request from iPhone was done")
        }
    }
}

/// P2 with P3: the state, what this iPhone won't do now, and Take Back or "Use the pod on this iPhone".
struct TrioOnWatchSheet: View {
    let model: TrioOnWatchPhoneModel
    /// Screenshot harness only.
    var presents: TrioOnWatchPhoneFixtureDialog?

    @Environment(\.dismiss) private var dismiss
    @State private var showingTakeBack = false
    @State private var isTakingBack = false
    @State private var showingNotInReach = false
    @State private var showingUsePod = false
    @State private var showingDiscard = false

    var body: some View {
        let status = model.status
        let banner = status.banner(now: Date())
        NavigationStack {
            List {
                Section {
                    Label {
                        Text(banner.title).font(.headline)
                    } icon: {
                        Image(systemName: banner.symbol).foregroundStyle(banner.tint)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    if let detail = status.sheetDetail {
                        Text(detail)
                    }
                    if status.phase != .podRefused {
                        Text(status.lastUpdate.map {
                            String(
                                localized: "Last update from Apple Watch: \($0.formatted(date: .omitted, time: .shortened)) (\($0.formattedTimeAgo()) ago)",
                                comment: "Trio on Watch sheet: time and age of the last record batch"
                            )
                        } ?? String(localized: "No update from Apple Watch yet.", comment: "Trio on Watch sheet"))
                            .foregroundStyle(.secondary)
                    }
                }

                if status.replacesLoopRing, status.phase != .takingBack, status.phase != .takingBackStuck {
                    Section {
                        ForEach(Self.blockedActions, id: \.self) { line in
                            Label(line, systemImage: "nosign").accessibilityElement(children: .combine)
                        }
                    } header: {
                        Text(String(
                            localized: "This iPhone won't, until Trio on Watch ends",
                            comment: "Trio on Watch sheet section"
                        ))
                    } footer: {
                        Text(String(
                            localized: "Your iPhone keeps showing glucose and sounding glucose alarms. Insulin and carbs on this iPhone include only what Apple Watch has sent so far. To suspend insulin, use Trio on your watch.",
                            comment: "Trio on Watch sheet footer"
                        ))
                    }
                }

                if status.phase == .takingBackStuck || status.phase == .unreadable || status.phase == .noUpdates {
                    Section {
                        Text(status.failSafeDetail)
                    }
                }

                if status.offersTakeBack {
                    Section {
                        if status.watchReachable, status.phase != .startUnconfirmed, status.phase != .starting,
                           status.phase != .takingBackStuck
                        {
                            Text(String(
                                localized: "End Trio on Watch on your watch to bring everything back.",
                                comment: "Trio on Watch sheet: the safer way while the watch is reachable"
                            ))
                        }
                        Button {
                            // the watch has already let go: nothing to confirm
                            if status.phase == .takingBackStuck { takeBack() } else { showingTakeBack = true }
                        } label: {
                            if isTakingBack {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text(String(
                                        localized: "Looking for your pump…",
                                        comment: "Trio on Watch sheet: before Take Back"
                                    ))
                                }
                            } else if status.phase == .takingBackStuck {
                                Text(String(
                                    localized: "Try Again",
                                    comment: "Trio on Watch sheet button: look for the pump again"
                                ))
                            } else {
                                Text(String(localized: "Take Back Pump", comment: "Trio on Watch sheet button"))
                            }
                        }
                        .disabled(isTakingBack)
                        .confirmationDialog(
                            String(localized: "Take Back Pump", comment: "Take Back confirmation title"),
                            isPresented: $showingTakeBack,
                            titleVisibility: .visible
                        ) {
                            let context = status.takeBackContext
                            Button(
                                TrioOnWatchPhoneStatus.takeBackButton(context),
                                role: context == .watchReachable ? .destructive : nil
                            ) {
                                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                                takeBack()
                            }
                            Button(String(localized: "Cancel"), role: .cancel) {}
                        } message: {
                            Text(TrioOnWatchPhoneStatus.takeBackMessage(status.takeBackContext, kind: status.pumpKind))
                        }
                        .alert(
                            String(localized: "Cannot Find Your Pump", comment: "Take Back: this iPhone did not find the pump"),
                            isPresented: $showingNotInReach
                        ) {
                            Button(TrioOnWatchPhoneStatus.takeBackButton(.watchReachable), role: .destructive) {
                                Task { await model.takeBack(force: true) }
                            }
                            Button(String(localized: "Cancel"), role: .cancel) {}
                        } message: {
                            Text(TrioOnWatchPhoneStatus.notInReachMessage(kind: status.pumpKind))
                        }
                    }
                }

                if status.offersUsePod {
                    Section {
                        Button(
                            status.pumpKind.text(
                                pod: String(localized: "Use the Pod on This iPhone", comment: "Trio on Watch sheet button"),
                                patch: String(localized: "Use the Patch on This iPhone", comment: "Trio on Watch sheet button"),
                                pump: String(localized: "Use the Pump on This iPhone", comment: "Trio on Watch sheet button")
                            )
                        ) {
                            showingUsePod = true
                        }
                        .confirmationDialog(
                            status.pumpKind.text(
                                pod: String(localized: "Use the Pod on This iPhone?", comment: "Confirmation title"),
                                patch: String(localized: "Use the Patch on This iPhone?", comment: "Confirmation title"),
                                pump: String(localized: "Use the Pump on This iPhone?", comment: "Confirmation title")
                            ),
                            isPresented: $showingUsePod,
                            titleVisibility: .visible
                        ) {
                            Button(
                                status.pumpKind.text(
                                    pod: String(localized: "Use the Pod on This iPhone", comment: "Confirmation button"),
                                    patch: String(localized: "Use the Patch on This iPhone", comment: "Confirmation button"),
                                    pump: String(localized: "Use the Pump on This iPhone", comment: "Confirmation button")
                                )
                            ) {
                                Task { await model.usePodOnThisPhone() }
                            }
                            Button(String(localized: "Cancel"), role: .cancel) {}
                        } message: {
                            Text(status.pumpKind.text(
                                pod: String(
                                    localized: "Only do this if no other device should control this pod. If another device still runs it, it stops when it next reaches your pod.",
                                    comment: "Use the pod on this iPhone confirmation message"
                                ),
                                patch: String(
                                    localized: "Only do this if no other device should control this patch. If another device still runs it, stop Trio there first: with a patch, that device may not notice right away.",
                                    comment: "Use the patch on this iPhone confirmation message"
                                ),
                                pump: String(
                                    localized: "Only do this if no other device should control this pump. If another device still runs it, stop Trio there first: that device may not notice right away.",
                                    comment: "Use the pump on this iPhone confirmation message"
                                )
                            ))
                        }
                    } footer: {
                        Text(status.refusedFooter)
                    }
                }

                if status.offersDiscard {
                    Section {
                        Button(
                            status.pumpKind.text(
                                pod: String(localized: "Discard Pod", comment: "Trio on Watch sheet button"),
                                patch: String(localized: "Discard Patch", comment: "Trio on Watch sheet button"),
                                pump: String(localized: "Discard Pump", comment: "Trio on Watch sheet button")
                            ),
                            role: .destructive
                        ) {
                            showingDiscard = true
                        }
                        .confirmationDialog(
                            status.pumpKind.text(
                                pod: String(localized: "Discard Pod?", comment: "Confirmation title"),
                                patch: String(localized: "Discard Patch?", comment: "Confirmation title"),
                                pump: String(localized: "Discard Pump?", comment: "Confirmation title")
                            ),
                            isPresented: $showingDiscard,
                            titleVisibility: .visible
                        ) {
                            Button(
                                status.pumpKind.text(
                                    pod: String(localized: "Discard Pod", comment: "Confirmation button"),
                                    patch: String(localized: "Discard Patch", comment: "Confirmation button"),
                                    pump: String(localized: "Discard Pump", comment: "Confirmation button")
                                ),
                                role: .destructive
                            ) {
                                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                                Task { await model.discardPump() }
                            }
                            Button(String(localized: "Cancel"), role: .cancel) {}
                        } message: {
                            Text(status.pumpKind.text(
                                pod: String(
                                    localized: "Only do this if your pod has stopped working or is already off your body. This iPhone stops using it without reaching it, so you can start a new pod.",
                                    comment: "Discard pod confirmation message"
                                ),
                                patch: String(
                                    localized: "Only do this if your patch has stopped working or is already off your body. This iPhone stops using it without reaching it, so you can start a new patch.",
                                    comment: "Discard patch confirmation message"
                                ),
                                pump: String(
                                    localized: "Only do this if your pump has stopped working. This iPhone stops using it without reaching it, so you can set up your pump again.",
                                    comment: "Discard pump confirmation message"
                                )
                            ))
                        }
                    } header: {
                        Text(status.pumpKind.text(
                            pod: String(localized: "Removed your pod?", comment: "Trio on Watch sheet header above Discard Pod"),
                            patch: String(
                                localized: "Removed your patch?",
                                comment: "Trio on Watch sheet header above Discard Patch"
                            ),
                            pump: String(
                                localized: "Pump not working?",
                                comment: "Trio on Watch sheet header above Discard Pump"
                            )
                        ))
                    } footer: {
                        Text(status.pumpKind.text(
                            pod: String(
                                localized: "If you removed your pod or it has stopped working, your iPhone cannot take it back. Discard it to start a new one.",
                                comment: "Trio on Watch sheet footer under Discard Pod"
                            ),
                            patch: String(
                                localized: "If you removed your patch or it has stopped working, your iPhone cannot take it back. Discard it to start a new one.",
                                comment: "Trio on Watch sheet footer under Discard Patch"
                            ),
                            pump: String(
                                localized: "If your pump has stopped working, your iPhone cannot take it back. Discard it to set it up again.",
                                comment: "Trio on Watch sheet footer under Discard Pump"
                            )
                        ))
                    }
                }
            }
            .navigationTitle(String(localized: "Trio on Watch", comment: "Trio on Watch sheet title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
            // the phone has the pump back, or it was discarded: nothing left to show
            .onChange(of: status.phase) { _, phase in
                if phase == .home { dismiss() }
            }
            .onAppear {
                switch presents {
                case .takeBack: showingTakeBack = true
                case .usePod: showingUsePod = true
                case nil: break
                }
            }
        }
    }

    private func takeBack() {
        isTakingBack = true
        Task {
            showingNotInReach = await model.takeBack() == .pumpNotInReach
            isTakingBack = false
        }
    }

    static var blockedActions: [String] {
        [
            String(localized: "Change basal or pump settings", comment: "Trio on Watch sheet: blocked on iPhone"),
            String(
                localized: "Log fat, protein, or insulin from a pen or syringe",
                comment: "Trio on Watch sheet: blocked on iPhone"
            ),
            String(
                localized: "Create or edit overrides and temp targets",
                comment: "Trio on Watch sheet: blocked on iPhone"
            ),
            String(
                localized: "Run remote commands or upload loop status to Nightscout",
                comment: "Trio on Watch sheet: blocked on iPhone"
            )
        ]
    }
}

enum TrioOnWatchPhoneFixtureDialog {
    case takeBack
    case usePod
}

#if DEBUG
    /// Screenshot harness: `-TrioOnWatchPhoneScreen <name>` shows a fixed status, and optionally opens the sheet or a
    /// dialog. UI only; the coordinator and the pump are never touched. Debug builds only.
    struct TrioOnWatchPhoneFixture {
        var status: TrioOnWatchPhoneStatus
        var opensSheet = false
        var dialog: TrioOnWatchPhoneFixtureDialog?
        /// "treatments", "adjustments" or "settings": the screen to open, showing its blocked note.
        var opens: String?

        /// Shows a bolus request at this step.
        var requestStage: WatchRequest.Stage?

        /// Screens with a blocked note show it while the harness runs.
        static var showsBlockedNotes: Bool { current != nil }

        static let current: TrioOnWatchPhoneFixture? = {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-TrioOnWatchPhoneScreen"), index + 1 < arguments.count else { return nil }
            return named(arguments[index + 1], now: Date())
        }()

        static func named(_ name: String, now: Date) -> TrioOnWatchPhoneFixture? {
            var status = TrioOnWatchPhoneStatus(
                lastUpdate: now.addingTimeInterval(-3 * 60),
                lastLoop: now.addingTimeInterval(-3 * 60),
                watchReachable: false
            )
            let parts = name.split(separator: "+").map(String.init)
            switch parts.first {
            case "starting": status.phase = .starting
            case "start-unconfirmed": status.phase = .startUnconfirmed
            case "in-control": status.phase = .inControl
            case "in-control-reachable":
                status.phase = .inControl
                status.watchReachable = true
            case "no-updates":
                status.phase = .noUpdates
                status.lastUpdate = now.addingTimeInterval(-34 * 60)
                status.lastLoop = now.addingTimeInterval(-36 * 60)
            case "taking-back": status.phase = .takingBack
            case "taking-back-stuck": status.phase = .takingBackStuck
            case "pod-refused":
                status.phase = .podRefused
                status.podRefusesSessions = true
            case "unreadable": status.phase = .unreadable
            default: return nil
            }
            status.watchLoopStatus = status.lastLoop.map {
                WatchLoanLoopStatus(
                    at: $0, iob: 1.35, cob: 18, eventualGlucose: 118, tempBasalRate: 0.85,
                    tempBasalEndsAt: now.addingTimeInterval(27 * 60), reservoir: 64, podEndsAt: now.addingTimeInterval(41 * 3600)
                )
            }
            if parts.contains("bolusing") {
                status.watchBolus = WatchLoanBolusProgress(units: 2.5, delivered: 1.15, startedAt: now.addingTimeInterval(-50))
            }
            var fixture = TrioOnWatchPhoneFixture(status: status)
            fixture.opensSheet = parts.contains("sheet") || parts.contains("takeback") || parts.contains("usepod")
            fixture.dialog = parts.contains("takeback") ? .takeBack : parts.contains("usepod") ? .usePod : nil
            fixture.opens = parts.first { ["treatments", "adjustments", "settings"].contains($0) }
            fixture.requestStage = parts.compactMap { part -> WatchRequest.Stage? in
                switch part {
                case "sending": return .sending
                case "slow": return .slow
                case "arrived": return .arrived
                case "done": return .done
                case "refused": return .refused("This would go over your max IOB of 6 U.")
                default: return nil
                }
            }.first
            return fixture
        }
    }
#endif

// MARK: - Drag the glucose onto the watch

/// Starting Trio on Watch from Home: hold the glucose, drag it onto the watch, then the hand-off.
@MainActor @Observable final class TrioOnWatchStartDrag {
    enum Step: Equatable {
        case idle
        case dragging
        case handOff(TrioOnWatchPhoneStart.Stage)
    }

    var step: Step = .idle
    /// The glucose on Home, in global coordinates.
    var ringFrame: CGRect = .zero
    var translation: CGSize = .zero
    /// The long press finished: the rest of this touch belongs to it.
    var holdStarted = false
    /// Dropped on the watch: the user confirms, with what changes, before the watch is asked.
    var isConfirming = false

    /// Home, in global coordinates; the overlay sets it.
    var screenFrame: CGRect = .zero

    var isActive: Bool { step != .idle }
    var ringCenter: CGPoint { CGPoint(x: ringFrame.midX + translation.width, y: ringFrame.midY + translation.height) }
    /// The watch to drop on: the lower half of Home, large enough to hit without aiming.
    var targetFrame: CGRect {
        guard !screenFrame.isEmpty else { return .zero }
        let top = max(screenFrame.midY, ringFrame.maxY + Self.targetGap)
        return CGRect(
            x: screenFrame.minX + Self.targetInset,
            y: top,
            width: screenFrame.width - 2 * Self.targetInset,
            height: max(0, screenFrame.maxY - Self.targetBottomInset - top)
        )
    }

    var isOverTarget: Bool { targetFrame.contains(ringCenter) }

    static let targetInset: CGFloat = 16
    /// Clear of the home indicator.
    static let targetBottomInset: CGFloat = 40
    static let targetGap: CGFloat = 40
    static let pollInterval: UInt64 = 500_000_000

    func reset() {
        step = .idle
        translation = .zero
        isConfirming = false
    }

    /// What the watch's own Start screen discloses; this Start doesn't show it.
    static func confirmationText(kind: WatchLoanPumpKind) -> String {
        [
            kind.text(
                pod: String(
                    localized: "Check that your pod and sensor don't end soon.",
                    comment: "Drag-to-watch Start confirmation"
                ),
                patch: String(
                    localized: "Check that your patch and sensor don't end soon.",
                    comment: "Drag-to-watch Start confirmation"
                ),
                pump: String(
                    localized: "Check that your pump has enough insulin and battery, and that your sensor doesn't end soon.",
                    comment: "Drag-to-watch Start confirmation"
                )
            ),
            String(
                localized: "On your watch, Trio's alarms may only tap your wrist when Silent Mode or a Focus is on. Keep your watch on and notifications allowed.",
                comment: "Watch Start disclosure about alarms (G-6b)"
            ),
            String(
                localized: "Nightscout updates and remote commands pause until you end Trio on Watch.",
                comment: "Watch Start disclosure for caregivers (G-8, V2-26)"
            )
        ].joined(separator: "\n\n")
    }

    /// Dropped on the watch: ask it to start, then follow the phone's loan state until the watch has the pump.
    func handOff(model: TrioOnWatchPhoneModel) async {
        let droppedAt = Date()
        withAnimation(.spring(duration: 0.45)) { step = .handOff(.handingOver) }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let answer = await model.startFromPhone()
        while case .handOff = step {
            await model.refresh()
            let stage = TrioOnWatchPhoneStart.stage(
                answer: answer,
                phase: model.status.phase,
                elapsed: Date().timeIntervalSince(droppedAt),
                kind: model.status.pumpKind
            )
            if step != .handOff(stage) {
                withAnimation(.spring(duration: 0.45)) { step = .handOff(stage) }
                switch stage {
                case .done: UINotificationFeedbackGenerator().notificationOccurred(.success)
                case .failed: UINotificationFeedbackGenerator().notificationOccurred(.error)
                case .handingOver,
                     .stillWaiting: break
                }
            }
            switch stage {
            case .done,
                 .failed: return
            case .handingOver,
                 .stillWaiting:
                try? await Task.sleep(nanoseconds: Self.pollInterval)
            }
        }
    }
}

/// Over all of Home while the glucose is held: the lifted glucose and the watch to drop it on, then the hand-off card.
struct TrioOnWatchStartOverlay<Ring: View>: View {
    @Bindable var drag: TrioOnWatchStartDrag
    let model: TrioOnWatchPhoneModel
    let reading: TrioOnWatchFaceCard.Reading?
    @ViewBuilder let ring: () -> Ring
    /// Opens the Trio on Watch screen, where control is taken back.
    let onEnd: () -> Void

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.3))
                switch drag.step {
                case .dragging:
                    dragging(origin: origin)
                case let .handOff(stage):
                    handOff(stage)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                case .idle:
                    EmptyView()
                }
            }
            .onAppear { drag.screenFrame = geo.frame(in: .global) }
            .onChange(of: geo.size) { drag.screenFrame = geo.frame(in: .global) }
        }
        .ignoresSafeArea()
        .transition(.opacity)
        .task(id: drag.step == .dragging) {
            // the watch app opening or closing turns the drop target on and off while the glucose is held
            while drag.step == .dragging, !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var watchReachable: Bool { model.status.watchReachable }

    @ViewBuilder private func dragging(origin: CGPoint) -> some View {
        let over = drag.isOverTarget && watchReachable
        let zone = drag.targetFrame.offsetBy(dx: -origin.x, dy: -origin.y)
        let ringAt = CGPoint(x: drag.ringCenter.x - origin.x, y: drag.ringCenter.y - origin.y)

        ZStack {
            Group {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color.white.opacity(over ? 0.18 : 0.06))
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(
                        TrioOnWatchFaceCard.gradient,
                        style: StrokeStyle(lineWidth: over ? 3 : 1.5, dash: over ? [] : [8, 6])
                    )
            }
            .shadow(color: TrioOnWatchFaceCard.glow.opacity(over ? 0.9 : 0.3), radius: over ? 22 : 8)
            .opacity(watchReachable ? 1 : 0.4)
            VStack(spacing: 12) {
                Image(systemName: "applewatch")
                    .font(.system(size: 44, weight: .medium))
                    .scaleEffect(over ? 1.2 : 1)
                    .opacity(watchReachable ? 1 : 0.4)
                    .accessibilityHidden(true)
                Text(targetText(over: over))
                    .font(.callout.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }
        }
        .frame(width: zone.width, height: zone.height)
        .position(x: zone.midX, y: zone.midY)
        .animation(.easeOut(duration: 0.15), value: over)

        ring()
            .scaleEffect(over ? 0.8 : 1.05)
            .shadow(color: TrioOnWatchFaceCard.glow.opacity(over ? 0.9 : 0.5), radius: over ? 26 : 16)
            .position(ringAt)
            .animation(.interactiveSpring(duration: 0.2), value: drag.translation)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func targetText(over: Bool) -> String {
        if !watchReachable {
            return String(
                localized: "Open Trio on your watch to start it from here",
                comment: "Drag-to-watch Start: the watch app isn't open"
            )
        }
        return over
            ? String(localized: "Release to start Trio on Watch", comment: "Drag-to-watch Start: over the watch")
            : String(localized: "Drag onto the watch", comment: "Drag-to-watch Start: the hint under the watch")
    }

    @ViewBuilder private func handOff(_ stage: TrioOnWatchPhoneStart.Stage) -> some View {
        VStack(spacing: 18) {
            TrioOnWatchFaceCard(reading: reading, stage: stage)
            VStack(spacing: 8) {
                Text(title(stage))
                    .font(.title3.weight(.semibold))
                Text(detail(stage))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)

            switch stage {
            case .done:
                Button(String(localized: "Done", comment: "Drag-to-watch Start: close after the watch took over")) {
                    close()
                }
                .buttonStyle(.borderedProminent)
                .tint(.insulin)
                Button(String(localized: "End Trio on Watch", comment: "Drag-to-watch Start: open the screen to take back")) {
                    close()
                    onEnd()
                }
                .font(.subheadline)
            case .failed:
                Button(String(localized: "OK", comment: "Dismiss button")) { close() }
                    .buttonStyle(.borderedProminent)
                    .tint(.insulin)
            case .handingOver,
                 .stillWaiting:
                // the hand-off goes on; Home's banner follows it
                Button(String(localized: "Hide", comment: "Drag-to-watch Start: hide the card while the hand-off goes on")) {
                    close()
                }
                .font(.subheadline)
            }
        }
        .padding(32)
        .frame(maxWidth: 380)
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.25)) { drag.reset() }
    }

    private func title(_ stage: TrioOnWatchPhoneStart.Stage) -> String {
        switch stage {
        case .handingOver:
            return String(localized: "Handing over to your watch…", comment: "Drag-to-watch Start: in progress")
        case .stillWaiting:
            return String(localized: "Waiting for your watch", comment: "Drag-to-watch Start: no confirmation yet")
        case .done:
            return String(localized: "Your watch is in control", comment: "Drag-to-watch Start: done")
        case .failed:
            return String(localized: "Trio on Watch didn't start", comment: "Drag-to-watch Start: failed")
        }
    }

    private func detail(_ stage: TrioOnWatchPhoneStart.Stage) -> String {
        let kind = model.status.pumpKind
        switch stage {
        case .handingOver:
            return String(localized: "Keep your iPhone and watch close.", comment: "Drag-to-watch Start: in progress")
        case .stillWaiting:
            return String(
                localized: "Your watch hasn't confirmed it has your pump. Check Trio on your watch.",
                comment: "Drag-to-watch Start: no confirmation yet"
            )
        case .done:
            return kind.text(
                pod: String(
                    localized: "It has your pod now and loops with its own sensor readings, the first within 5 minutes.",
                    comment: "Drag-to-watch Start: done"
                ),
                patch: String(
                    localized: "It has your patch now and loops with its own sensor readings, the first within 5 minutes.",
                    comment: "Drag-to-watch Start: done"
                ),
                pump: String(
                    localized: "It has your pump now and loops with its own sensor readings, the first within 5 minutes.",
                    comment: "Drag-to-watch Start: done"
                )
            )
        case let .failed(text):
            return text
        }
    }
}

/// The watch the glucose was dropped on: the reading, then how the hand-off is going.
struct TrioOnWatchFaceCard: View {
    struct Reading: Equatable {
        var value: String
        var delta: String
        var date: Date?
    }

    let reading: Reading?
    let stage: TrioOnWatchPhoneStart.Stage

    static let glow = Color(red: 0.62, green: 0.42, blue: 0.98)
    static let gradient = LinearGradient(
        colors: [Color(red: 0.72, green: 0.34, blue: 1), Color(red: 0.26, green: 0.73, blue: 0.91)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        ZStack {
            // the band
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.gray.opacity(0.22))
                .frame(width: 112, height: 270)
            VStack(spacing: 4) {
                if let date = reading?.date {
                    Text(date, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(reading?.value ?? "--")
                    .font(.system(size: 46, weight: .bold, design: .rounded))
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                if let delta = reading?.delta, !delta.isEmpty {
                    Text(delta)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                badge
                    .padding(.top, 6)
            }
            .foregroundStyle(.white)
            .padding(14)
            .frame(width: 168, height: 196)
            .background(RoundedRectangle(cornerRadius: 42, style: .continuous).fill(Color.black))
            .overlay(RoundedRectangle(cornerRadius: 42, style: .continuous).strokeBorder(Self.gradient, lineWidth: 4))
            .shadow(color: Self.glow.opacity(0.55), radius: 22)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var badge: some View {
        switch stage {
        case .handingOver,
             .stillWaiting:
            ProgressView()
                .tint(.white)
        case .done:
            Label(
                String(localized: "Trio on Watch", comment: "Badge on the watch card once the watch took over"),
                systemImage: "checkmark"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.loopGreen)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.loopGreen.opacity(0.2)))
        case .failed:
            Image(systemName: "xmark")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.loopRed)
        }
    }
}

extension TrioOnWatchPhoneStatus {
    /// Why this iPhone sends the pump nothing while it is home.
    var refusedFooter: String {
        if podReleasedAtHome {
            return pumpKind.text(
                pod: String(
                    localized: "Your pod was handed off and not taken back, so this iPhone isn't sending it commands.",
                    comment: "Trio on Watch sheet footer for a pod released at home"
                ),
                patch: String(
                    localized: "Your patch was handed off and not taken back, so this iPhone isn't sending it commands.",
                    comment: "Trio on Watch sheet footer for a patch released at home"
                ),
                pump: String(
                    localized: "Your pump was handed off and not taken back, so this iPhone isn't sending it commands.",
                    comment: "Trio on Watch sheet footer for a pump released at home"
                )
            )
        }
        return pumpKind.text(
            pod: String(
                localized: "Another device used your pod, so this iPhone stopped sending it commands.",
                comment: "Trio on Watch sheet footer for a refused pod"
            ),
            patch: String(
                localized: "Another device used your patch, so this iPhone stopped sending it commands.",
                comment: "Trio on Watch sheet footer for a refused patch"
            ),
            pump: String(
                localized: "Another device used your pump, so this iPhone stopped sending it commands.",
                comment: "Trio on Watch sheet footer for a refused pump"
            )
        )
    }
}

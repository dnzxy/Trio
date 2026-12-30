import Foundation
import SwiftUI
import WatchKit

struct BolusConfirmationView: View {
    @Binding var navigationPath: NavigationPath
    let state: WatchState
    @Binding var bolusAmount: Double
    @Binding var confirmationProgress: Double

    @FocusState private var isCrownFocused: Bool

    var trioBackgroundColor = LinearGradient(
        gradient: Gradient(colors: [Color.bgDarkBlue, Color.bgDarkerDarkBlue]),
        startPoint: .top,
        endPoint: .bottom
    )

    private var tint: Color { state.isExternalInsulin ? .purple : .insulin }

    var body: some View {
        let units = LoanTreatments.units(bolusAmount, increment: state.bolusIncrement)

        VStack(spacing: 10) {
            Spacer()

            VStack {
                if state.carbsAmount > 0 {
                    HStack {
                        Text("Carbs:")
                        Spacer()
                        Text("\(state.carbsAmount) g")
                            .bold()
                            .foregroundStyle(.orange)
                    }.padding(.horizontal)
                }

                HStack {
                    if state.isExternalInsulin {
                        Text(String(localized: "External", comment: "Watch: insulin the pump didn't give"))
                    } else {
                        Text("Bolus")
                    }
                    Spacer()
                    Text(LoanTreatments.text(units, unit: String(localized: "U", comment: "Insulin unit")))
                        .bold()
                        .foregroundStyle(tint)
                }.padding(.horizontal)

                if state.isExternalInsulin {
                    Text(String(
                        localized: "Only logged. Your pump gives nothing.",
                        comment: "Watch confirm screen for external insulin"
                    ))
                        .font(.footnote)
                        .foregroundStyle(tint)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ProgressView(value: confirmationProgress, total: 1.0)
                .tint(confirmationProgress >= 1.0 ? .loopGreen : .gray)
                .padding(.horizontal)

            Text("To confirm, dial crown.").font(.footnote)

            Spacer()

            Button("Cancel") {
                state.clearEntry()
                navigationPath.removeLast(navigationPath.count)
            }
            .buttonStyle(.bordered)
        }
        .focusable(true)
        .focused($isCrownFocused)
        .digitalCrownRotation(
            $confirmationProgress,
            from: 0.0,
            through: 1.0,
            by: state.confirmBolusFaster ? 0.5 : 0.05,
            sensitivity: .medium,
            isContinuous: false,
            isHapticFeedbackEnabled: true
        )
        .onAppear {
            isCrownFocused = true
        }
        // VoiceOver may not turn the crown (DD-14, check on a device); only while the watch holds the pump
        .accessibilityActions {
            if LoanTreatments.host != nil {
                Button(String(localized: "Confirm bolus", comment: "Watch accessibility action: confirms the bolus")) {
                    confirmationProgress = 1.0
                }
            }
        }
        .onChange(of: confirmationProgress) { _, newValue in
            if newValue >= 1.0 {
                WKInterfaceDevice.current().play(.success)

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    // while the watch holds the pump it doses itself; an expired entry takes the refusal path below
                    if let host = LoanTreatments.host, let limits = host.bolusLimits, state.isEntryFresh() {
                        let units = LoanTreatments.units(bolusAmount, increment: limits.increment)
                        let carbs = Decimal(state.carbsAmount)
                        let isExternal = state.isExternalInsulin
                        state.clearEntry()
                        if isExternal {
                            let id = UUID()
                            Task { await host.addExternalInsulin(units, carbs: carbs, id: id) }
                            navigationPath.append(LoanExternalInsulin(id: id))
                            return
                        }
                        host.bolus = .idle
                        Task { await host.requestBolus(units: units, carbs: carbs) }
                        navigationPath.append(LoanBolusRequest(units: units, withCarbs: carbs > 0, requestedAt: Date()))
                        return
                    }
                    // Sends carbs and bolus, or refuses an entry older than 2 min; either way the entry is cleared
                    state.sendConfirmedEntry(bolusAmount: units)
                    navigationPath.append(NavigationDestinations.acknowledgmentPending)
                }
            } else if newValue > 0 {
                WKInterfaceDevice.current().play(.click)
            }
        }
        .navigationTitle("Confirm")
        .background(trioBackgroundColor)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Image(
                    systemName: Self.crownHintSymbolName(
                        wristLocation: WKInterfaceDevice.current().wristLocation,
                        crownOrientation: WKInterfaceDevice.current().crownOrientation
                    )
                )
                .symbolRenderingMode(.palette)
                .foregroundStyle(tint, Color.primary)
                .symbolEffect(
                    .variableColor.reversing,
                    options: .speed(100).repeating
                )
            }
        }
    }
}

extension BolusConfirmationView {
    /// SF Symbol shown in the toolbar to hint which way to turn the Digital Crown to confirm the bolus.
    ///
    /// watchOS measures crown turns relative to the screen, so the turn that fills the confirmation bar depends only on
    /// which side of the screen the crown is on, not on the wrist. Both settings are taken so tests can check every
    /// combination of how the watch is worn.
    static func crownHintSymbolName(
        wristLocation _: WKInterfaceDeviceWristLocation,
        crownOrientation: WKInterfaceDeviceCrownOrientation
    ) -> String {
        crownOrientation == .right ? "digitalcrown.arrow.clockwise.fill" : "digitalcrown.arrow.counterclockwise.fill"
    }
}

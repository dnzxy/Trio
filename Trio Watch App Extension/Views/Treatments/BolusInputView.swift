import Foundation
import SwiftUI
import WatchKit

// MARK: - Bolus Input View

struct BolusInputView: View {
    @Binding var navigationPath: NavigationPath
    @State private var bolusAmount = 0.0

    let state: WatchState

    @FocusState private var isCrownFocused: Bool

    private var effectiveBolusLimit: Double {
        Double(truncating: maxUnits as NSNumber)
    }

    private var maxUnits: Decimal {
        state.isExternalInsulin ? state.maxBolus * PumpSettings.maxExternalFactor : state.maxBolus
    }

    private var tint: Color { state.isExternalInsulin ? .purple : .insulin }

    var trioBackgroundColor = LinearGradient(
        gradient: Gradient(colors: [Color.bgDarkBlue, Color.bgDarkerDarkBlue]),
        startPoint: .top,
        endPoint: .bottom
    )

    var body: some View {
        let units = LoanTreatments.units(bolusAmount, increment: state.bolusIncrement)
        let adjustedBolusAmount = Double(truncating: units as NSNumber)

        // In the "Meal & Bolus" flow the user can dial insulin down to zero (or the
        // recommendation itself is zero). In that case there is nothing to bolus, so
        // offer a plain "Log Carbs" action instead of a dead-end disabled button.
        let isCarbsOnly = state.carbsAmount > 0 && adjustedBolusAmount <= 0
        // while the watch holds the pump, the phone's low-glucose warning (DD-8)
        let lowWarning = isCarbsOnly || state.isExternalInsulin ? nil : LoanTreatments.host?.lowGlucoseBolusWarning()
        let actionButtonLabel = isCarbsOnly
            ? String(localized: "No Bolus, Log Carbs", comment: "Button Label to Log Carbs on Watch")
            : state.isExternalInsulin ? String(localized: "Log External Insulin") : (
                lowWarning?.shouldConfirm == true
                    ? String(localized: "Ignore Warning and Enact Bolus") : String(localized: "Enact Bolus")
            )

        VStack {
            if state.showBolusCalculationProgress {
                ProgressView(String(
                    localized: "Calculating Bolus...",
                    comment: "Progress view text on watch when calculating bolus"
                ))
                Spacer()
            } else {
                if effectiveBolusLimit <= 0 {
                    VStack(spacing: 8) {
                        Text("Bolus limit cannot be fetched from phone!").font(.headline)
                        Text("Check device settings, connect to phone, and try again.").font(.caption)
                    }
                    .scenePadding()
                } else {
                    if state.carbsAmount > 0 {
                        // Display the current carb amount
                        HStack {
                            Text("Carbs:").bold().font(.subheadline).padding(.leading)
                            Text("\(state.carbsAmount) g").font(.subheadline).foregroundStyle(Color.orange)
                            Spacer()
                        }
                    }

                    Spacer()

                    HStack {
                        // "-" Button
                        Button(action: {
                            if bolusAmount > 0 { bolusAmount -= Double(truncating: state.bolusIncrement as NSNumber) }
                        }) {
                            Image(systemName: "minus.circle.fill")
                                .font(.title3)
                                .tint(Color.insulin)
                        }
                        .buttonStyle(.borderless)
                        .disabled(bolusAmount <= 0)

                        Spacer()

                        Text(LoanTreatments.text(units, unit: String(localized: "U", comment: "Insulin unit")))
                            .fontWeight(.bold)
                            .font(.system(.title2, design: .rounded))
                            .foregroundColor(bolusAmount > 0.0 && bolusAmount >= effectiveBolusLimit ? .loopRed : .primary)
                            .focusable(true)
                            .focused($isCrownFocused)
                            .digitalCrownRotation(
                                $bolusAmount,
                                from: 0,
                                through: effectiveBolusLimit,
                                by: Double(truncating: state.bolusIncrement as NSNumber),
                                sensitivity: .medium,
                                isContinuous: false,
                                isHapticFeedbackEnabled: true
                            )

                        Spacer()

                        // "+" Button
                        Button(action: {
                            bolusAmount = min(
                                effectiveBolusLimit,
                                bolusAmount + Double(truncating: state.bolusIncrement as NSNumber)
                            )
                        }) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                                .tint(Color.insulin)
                        }
                        .buttonStyle(.borderless)
                        .disabled(bolusAmount >= effectiveBolusLimit)
                    }.padding(.horizontal)

                    Group {
                        if state.isExternalInsulin { Text("External Insulin") } else { Text("Insulin") }
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .padding(.bottom)

                    Spacer()

                    if bolusAmount > 0.0 && bolusAmount >= effectiveBolusLimit {
                        Text("Bolus Limit Reached!")
                            .font(.footnote)
                            .foregroundColor(.loopRed)
                    }

                    if let lowWarning {
                        Text(lowWarning.message)
                            .font(.footnote)
                            .foregroundColor(.loopRed)
                    }

                    Button(actionButtonLabel) {
                        if isCarbsOnly, let host = LoanTreatments.host, state.isEntryFresh() {
                            let grams = state.carbsAmount
                            state.clearEntry()
                            Task { await host.addCarbs(Decimal(grams)) }
                            navigationPath.append(LoanCarbsSaved(grams: grams))
                        } else if isCarbsOnly {
                            state.sendCarbsEntry(state.carbsAmount)
                            navigationPath.append(NavigationDestinations.acknowledgmentPending)
                        } else {
                            state.bolusAmount = min(bolusAmount, effectiveBolusLimit)
                            navigationPath.append(NavigationDestinations.bolusConfirm)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(tint)
                    .disabled(!isCarbsOnly && (!(bolusAmount > 0.0) || bolusAmount > effectiveBolusLimit))

                    if !state.isExternalInsulin {
                        Text(String(
                            format: "\(String(localized: "Recommended:", comment: "Recommended bolus on Watch")) %.1f \(String(localized: "U", comment: "Insulin unit"))",
                            NSDecimalNumber(decimal: state.recommendedBolus).doubleValue
                        ))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .background(trioBackgroundColor)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { state.isExternalInsulin.toggle() } label: {
                    Image(systemName: state.isExternalInsulin ? "cross.vial.fill" : "syringe.fill")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 14, height: 14)
                        .padding()
                        .background(tint)
                        .foregroundStyle(.white)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("External Insulin"))
                .accessibilityAddTraits(state.isExternalInsulin ? .isSelected : [])
            }
        }
        .onChange(of: state.isExternalInsulin) { _, isExternal in
            state.markEntryEdited()
            // an amount given by pen never becomes a pump bolus
            if !isExternal { bolusAmount = Double(truncating: NSDecimalNumber(decimal: state.recommendedBolus)) }
        }
        // The entry's 2 min clock restarts whenever the amount changes, including a recommendation landing
        .onChange(of: bolusAmount) { state.markEntryEdited() }
        .onAppear {
            state.markEntryEdited()
            // Set initial bolus amount to recommended value
            // Only do this if user has not updated amount previously, e.g., when navigating to next and then back to this view
            // while the watch holds the pump, limits and the recommendation come from the watch, not the phone
            if let host = LoanTreatments.host, let limits = host.bolusLimits {
                state.maxBolus = limits.maxBolus
                state.bolusIncrement = limits.increment
                if bolusAmount == 0 {
                    state.recommendedBolus = host.recommendBolus(carbs: Decimal(state.carbsAmount))?.insulinCalculated ?? 0
                    bolusAmount = Double(truncating: NSDecimalNumber(decimal: state.recommendedBolus))
                }
            } else if bolusAmount == 0 {
                state.requestBolusRecommendation()
                bolusAmount = Double(truncating: NSDecimalNumber(decimal: state.recommendedBolus))
            }
        }
        // Add onChange to update bolus amount when recommendation changes
        .onChange(of: state.recommendedBolus) { oldValue, newValue in
            // The recommendation is for the pump
            guard !state.isExternalInsulin else { return }
            // Only update if user hasn't modified the value OR if recommendation hasn't changed
            if bolusAmount == 0 || oldValue != newValue {
                bolusAmount = Double(truncating: NSDecimalNumber(decimal: newValue))
            }
        }
    }
}

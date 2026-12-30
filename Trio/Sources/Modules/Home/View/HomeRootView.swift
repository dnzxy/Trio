import CoreData
import SpriteKit
import SwiftDate
import SwiftUI
import Swinject

extension Home {
    struct RootView: BaseView {
        let resolver: Resolver

        @Environment(\.managedObjectContext) var moc
        @Environment(\.colorScheme) var colorScheme
        @Environment(AppState.self) var appState

        @State var state = StateModel()

        @State var settingsPath = NavigationPath()
        @State var settingsSearchHighlight = SettingsSearchHighlight()
        @State var isStatusPopupPresented = false
        @State var showCancelAlert = false
        @State var showCancelConfirmDialog = false
        @State var isConfirmStopOverrideShown = false
        @State var isConfirmStopOverridePresented = false
        @State var isConfirmStopTempTargetShown = false
        @State var isMenuPresented = false
        @State var showTreatments = false
        @State var selectedTab: Int = 0
        static let treatmentTabTag = 4
        @State var showQuickPickTreatmentsPicker = false
        @State var showQuickPickTreatmentsNoHistory = false
        @State var showPumpSelection: Bool = false
        @State var showCGMSelection: Bool = false
        @State var pendingPump: PumpCatalogEntry?
        @State var pendingCGM: CGMCatalogEntry?
        @State var showSnoozeSheet: Bool = false
        @State var showManualGlucose: Bool = false
        @State var showReleaseNotes: Bool = false
        @State var trioOnWatch = TrioOnWatchPhoneModel()
        @State var showTrioOnWatch = false
        @State var watchRequests: WatchRequestCenter?
        @State var showWatchRequestProblem = false
        @State var watchStartDrag = TrioOnWatchStartDrag()
        /// True while a touch holds the glucose; resets on its own when the system cancels the touch.
        @GestureState var glucoseTouched = false
        @ObservedObject var releaseNotesService = ReleaseNotesService.shared
        // Pull-down-to-force-loop (see HomeRootView+Refresh.swift)
        @State var pullOffset: CGFloat = 0
        @State var isRefreshArmed = false
        @State var isForcingLoop = false
        @State var notificationsDisabled = false
        /// Date under the finger while the chart is scrubbed, else nil. Owned here because the
        /// readout lives in the meal slot, outside the chart.
        @State var chartSelection: Date? = nil
        /// Last scrub position that resolved to a reading / a determination. The readout renders
        /// from these, so holes decay instead of flickering the slot (see `updateChartReadout`).
        /// They outlive the readout itself — it needs values to fade out with.
        @State var chartReadoutDate: Date? = nil
        @State var chartReadoutDeterminationDate: Date? = nil
        /// Whether the readout owns the meal slot. The one thing the fade is keyed on.
        @State var isChartReadoutVisible = false

        @FetchRequest(fetchRequest: OverrideStored.fetch(
            NSPredicate.lastActiveOverride,
            ascending: false,
            fetchLimit: 1
        )) var latestOverride: FetchedResults<OverrideStored>

        @FetchRequest(fetchRequest: TempTargetStored.fetch(
            NSPredicate.lastActiveTempTarget,
            ascending: false,
            fetchLimit: 1
        )) var latestTempTarget: FetchedResults<TempTargetStored>

        var historySFSymbol: String {
            "book.pages"
        }

        @ViewBuilder func mainChart(geo: GeometryProxy) -> some View {
            // the chart is the only flexible zone: it takes what the fixed slots leave over
            let chartHeight = max(
                geo.size.height - HomeLayout.headerHeight - HomeLayout.mealSlotHeight - HomeLayout.bottomZoneHeight,
                HomeLayout.chartMinHeight
            )
            ZStack {
                MainChartView(
                    geo: geo,
                    chartHeight: chartHeight,
                    units: state.units,
                    highGlucose: state.highGlucose,
                    lowGlucose: state.lowGlucose,
                    currentGlucoseTarget: state.currentGlucoseTarget,
                    glucoseColorScheme: state.glucoseColorScheme,
                    displayXgridLines: state.displayXgridLines,
                    displayYgridLines: state.displayYgridLines,
                    thresholdLines: state.thresholdLines,
                    state: state,
                    selection: $chartSelection
                )
            }
            // enforce the zone budget; panes flex within it
            .frame(height: chartHeight)
            .overlay(alignment: .bottomTrailing) {
                chartInfoButton
                    .offset(x: 0, y: -18)
            }
            .overlay(alignment: .topLeading) {
                if let profileName = state.activeTherapyProfileName {
                    HStack(spacing: 3) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 11, weight: .semibold))
                        Text(profileName)
                            .font(.system(size: 13, weight: .semibold))
                            .fontDesign(.rounded)
                            .lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .glassMaterialFill(Capsule())
                    .frame(height: chartHeight * 0.10)
                    .padding(.leading, 16)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Active profile \(profileName)"))
                }
            }
            .overlay(alignment: .topTrailing) {
                // borderless capsule (not a control); centered in the basal
                // pane band so it clears the y-axis labels on every device size
                if let basal = currentBasalReadout {
                    HStack(spacing: 3) {
                        if basal.isManual {
                            Image(systemName: "hand.raised.fill")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(basal.label)
                            .font(.system(size: 14, weight: .semibold))
                            .fontDesign(.rounded)
                    }
                    .foregroundStyle(basal.isManual ? Color.loopManualTemp : Color.insulin)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .glassMaterialFill(Capsule())
                    .frame(height: chartHeight * 0.10)
                    .padding(.trailing, 16)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(basal.accessibilityLabel))
                }
            }
        }

        /// Rate pill: what the pump delivers, and whether the temp is the user's own.
        private var currentBasalReadout: (label: String, accessibilityLabel: String, isManual: Bool)? {
            if trioOnWatch.status.replacesLoopRing {
                // the watch's pump state; its scheduled rate isn't sent, so only a temp or a suspension shows
                guard let watch = trioOnWatch.status.mirrored(now: state.timerDate) else { return nil }
                if watch.insulinSuspended {
                    let label = String(localized: "Suspended", comment: "Basal delivery suspended on the pump")
                    return (label, label, false)
                }
                guard let rate = watch.tempBasalRate, watch.tempBasalEndsAt.map({ $0 > state.timerDate }) ?? true
                else { return nil }
                return (basalRateLabel(rate), basalRateAccessibilityLabel(rate), false)
            }
            switch state.activeBasalDelivery {
            case .none:
                return nil
            case .suspended:
                let label = String(localized: "Suspended", comment: "Basal delivery suspended on the pump")
                return (label, label, false)
            case let .temp(rate):
                let manual = state.manualTempBasal
                let label = basalRateLabel(rate)
                let spoken = manual
                    ? String(
                        localized: "Manual basal \(basalRateAccessibilityLabel(rate))",
                        comment: "Accessibility: manual temp basal rate the user set on the pump"
                    )
                    : basalRateAccessibilityLabel(rate)
                return (label, spoken, manual)
            case let .scheduled(rate):
                return (basalRateLabel(rate), basalRateAccessibilityLabel(rate), false)
            }
        }

        private func basalRateLabel(_ rate: Decimal) -> String {
            rate.formatted(.insulin) + String(localized: " U/hr", comment: "Unit per hour with space")
        }

        private func basalRateAccessibilityLabel(_ rate: Decimal) -> String {
            rate.formatted(.insulin) + " " + UnitSpelling.spoken("U/hr")
        }

        @ViewBuilder private var chartInfoButton: some View {
            Button {
                state.isLegendPresented.toggle()
            } label: {
                // styled to match the alarm bell pill in the meal row
                Image(systemName: "info")
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Circle()
                            .stroke(Color.primary.opacity(0.4), lineWidth: 2)
                    )
                    .accessibilityLabel(Text("Chart legend"))
            }
            .buttonStyle(.plain)
            .contentShape(Circle())
            .padding(.bottom, 6)
            // same trailing inset as the alarm bell in the meal row
            .padding(.trailing, 16)
        }

        @ViewBuilder func mainViewElements(_ geo: GeometryProxy) -> some View {
            // viewport-sized content: rubber-bands for the pull-down, never scrolls
            ScrollView(.vertical, showsIndicators: false) {
                dashboardContent(geo)
                    .padding(.top, isForcingLoop ? HomeLayout.refreshIndicatorHeight : 0)
                    .animation(.easeInOut(duration: 0.25), value: isForcingLoop)
                    .background(
                        GeometryReader { g in
                            Color.clear.preference(
                                key: HomePullOffsetKey.self,
                                value: g.frame(in: .named("homeScroll")).minY
                            )
                        }
                    )
            }
            .coordinateSpace(name: "homeScroll")
            .scrollBounceBehavior(.always, axes: [.vertical])
            .modifier(HomePullOffsetReader(onChange: handlePullChange))
            .onPreferenceChange(HomePullOffsetKey.self) { handlePullChange($0) }
            .overlay(alignment: .top) { pullToRefreshIndicator }
            // safe-area anchor: the tab bar can never cover the bottom controls
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomControls()
            }
            .background(appState.trioBackgroundColor(for: colorScheme))
            .onReceive(
                resolver.resolve(AlertPermissionsChecker.self)!.$notificationsDisabled,
                perform: {
                    if notificationsDisabled != $0 {
                        notificationsDisabled = $0
                        if notificationsDisabled {
                            debug(.alerts, "Notifications are disabled in iOS settings")
                        }
                    }
                }
            )
        }

        @ViewBuilder private func dashboardContent(_ geo: GeometryProxy) -> some View {
            VStack(spacing: 0) {
                ZStack {
                    if let apsManager = state.apsManager, let bluetoothManager = apsManager.bluetoothManager,
                       bluetoothManager.bluetoothAuthorization != .authorized
                    {
                        BluetoothRequiredView()
                    } else {
                        HStack(alignment: .center, spacing: 0) {
                            pumpView
                                .frame(maxWidth: .infinity, alignment: .leading)

                            glucoseView
                                .frame(width: 130)

                            rightHeaderPanel()
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(.horizontal, 20)
                    }
                }
                // fixed slot: header state changes never reflow the zones below
                .frame(height: HomeLayout.headerHeight)

                mealPanel()
                    .frame(height: HomeLayout.mealSlotHeight)
                    // Fades the readout in and out. Keyed on visibility, not on the date: a
                    // scrub step leaves the flag alone, so only the swap animates and the
                    // values inside keep updating unanimated.
                    .animation(ChartSelectionLookup.readoutFade, value: isChartReadoutVisible)
                    .task(id: chartSelection) { await updateChartReadout() }

                mainChart(geo: geo)
            }
            .frame(maxWidth: .infinity)
        }

        @ViewBuilder func mainView() -> some View {
            GeometryReader { geo in
                mainViewElements(geo)
                    // fixed zones bust beyond XXL; cap dashboard type size
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            // no inline text input here; a stale keyboard inset must never shrink the zone budget
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .onAppear {
                configureView()
            }
            .task {
                await releaseNotesService.load()
            }
            .task {
                trioOnWatch.attach(resolver)
                watchRequests = resolver.resolve(WatchRequestCenter.self)
                #if DEBUG
                    if let fixture = TrioOnWatchPhoneFixture.current, let stage = fixture.requestStage {
                        let treatment: WatchLoanTreatment = fixture.opens == "adjustments"
                            ? .startAdjustment(.override, presetID: "") : .bolus(units: 1.5, carbs: 20)
                        watchRequests?.show(WatchRequest(treatment: treatment, presetName: "Exercise", stage: stage))
                    }
                    if TrioOnWatchPhoneFixture.current?.opensSheet == true { showTrioOnWatch = true }
                    switch TrioOnWatchPhoneFixture.current?.opens {
                    case "treatments": state.showModal(for: .treatmentView)
                    case "adjustments": selectedTab = 2
                    case "settings": selectedTab = 3
                    default: break
                    }
                #endif
                while !Task.isCancelled {
                    await trioOnWatch.refresh()
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
            .onChange(of: trioOnWatch.status.replacesLoopRing, initial: true) { _, watchHasPump in
                state.watchHoldsPump = watchHasPump
            }
            .onChange(of: trioOnWatch.status.watchBolus, initial: true) { _, bolus in
                state.watchBolus = bolus
            }
            .onChange(of: watchRequests?.shown) {
                // the bolus bar follows the watch's answer without waiting for the next poll
                Task { await trioOnWatch.refresh() }
            }
            .alert(
                String(localized: "Bolus not cancelled", comment: "Alert title when Apple Watch did not cancel a bolus"),
                isPresented: Binding(
                    get: { state.watchBolusCancelFailure != nil },
                    set: { if !$0 { state.watchBolusCancelFailure = nil } }
                )
            ) {
                Button(String(localized: "OK"), role: .cancel) {}
            } message: {
                Text(state.watchBolusCancelFailure ?? "")
            }
            .sheet(isPresented: $showTrioOnWatch) {
                #if DEBUG
                    TrioOnWatchSheet(model: trioOnWatch, presents: TrioOnWatchPhoneFixture.current?.dialog)
                #else
                    TrioOnWatchSheet(model: trioOnWatch)
                #endif
            }
            .navigationTitle("Home")
            .navigationBarHidden(true)
            .blur(radius: state.isLoopStatusPresented ? 3 : 0)
            .sheet(isPresented: $state.isLoopStatusPresented) {
                LoopStatusView(state: state)
            }
            .sheet(isPresented: $state.isLegendPresented) {
                ChartLegendView(state: state)
            }
            .sheet(isPresented: $showSnoozeSheet) {
                SnoozeAlertsSheetView(resolver: resolver, isPresented: $showSnoozeSheet)
            }
            .sheet(isPresented: $showReleaseNotes) {
                if let notes = releaseNotesService.notes {
                    ReleaseNotesSheetView(notes: notes) {
                        releaseNotesService.acknowledge()
                    }
                }
            }
            .sheet(isPresented: $showManualGlucose) {
                ManualGlucoseEntryView(units: state.units, isPresented: $showManualGlucose) { amount in
                    state.addManualGlucose(amount)
                }
            }
            // DEVICE SELECTION (pump + CGM)
            .devicePickers(
                showPumpSelection: $showPumpSelection,
                showCGMSelection: $showCGMSelection,
                pendingPump: $pendingPump,
                pendingCGM: $pendingCGM,
                state: state
            )
            .sheet(isPresented: $state.shouldDisplayPumpSetupSheet) {
                if let pumpManager = state.provider.apsManager.pumpManager {
                    PumpConfig.PumpSettingsView(
                        pumpManager: pumpManager,
                        bluetoothManager: state.provider.apsManager.bluetoothManager!,
                        watchLoanGate: resolver.resolve(WatchLoanGate.self)!,
                        completionDelegate: state,
                        setupDelegate: state
                    )
                } else if let pumpEntry = state.setupPumpEntry {
                    PumpConfig.PumpSetupView(
                        pumpEntry: pumpEntry,
                        pumpInitialSettings: state.pumpInitialSettings,
                        bluetoothManager: state.provider.apsManager.bluetoothManager!,
                        watchLoanGate: resolver.resolve(WatchLoanGate.self)!,
                        completionDelegate: state,
                        setupDelegate: state
                    )
                }
            }
            // CGM RELATED
            .sheet(isPresented: $state.shouldDisplayCGMSetupSheet) {
                switch state.cgmCurrent.type {
                case .nightscout,
                     .none,
                     .simulator,
                     .xdrip:
                    CGMSettings.CustomCGMOptionsView(
                        resolver: self.resolver,
                        state: state.cgmStateModel,
                        cgmCurrent: state.cgmCurrent,
                        deleteCGM: state.deleteCGM
                    )
                    .environment(settingsSearchHighlight)
                case .plugin:
                    if let fetchGlucoseManager = state.fetchGlucoseManager,
                       let cgmManager = fetchGlucoseManager.cgmManager,
                       state.cgmCurrent.type == fetchGlucoseManager.cgmGlucoseSourceType,
                       state.cgmCurrent.id == fetchGlucoseManager.cgmGlucosePluginId
                    {
                        CGMSettings.CGMSettingsView(
                            cgmManager: cgmManager,
                            bluetoothManager: state.provider.apsManager.bluetoothManager!,
                            unit: state.settingsManager.settings.units,
                            completionDelegate: state
                        )
                    } else {
                        CGMSettings.CGMSetupView(
                            CGMType: state.cgmCurrent,
                            bluetoothManager: state.provider.apsManager.bluetoothManager!,
                            unit: state.settingsManager.settings.units,
                            completionDelegate: state,
                            setupDelegate: state,
                            pluginCGMManager: self.state.pluginCGMManager
                        )
                    }
                }
            }
        }

        /// iOS 26 with UIDesignRequiresCompatibility draws the classic tab bar, not glass;
        /// iOS 27 ignores the key
        private static let designRequiresCompatibility: Bool = {
            if #available(iOS 27.0, *) { return false }
            return Bundle.main.object(forInfoDictionaryKey: "UIDesignRequiresCompatibility") as? Bool ?? false
        }()

        @ViewBuilder func tabBar() -> some View {
            if #available(iOS 26.0, *), !RootView.designRequiresCompatibility {
                modernTabBar()
            } else {
                legacyTabBar()
            }
        }

        /// Legacy layout on the glass bar: a dead middle slot with the
        /// treatment button overlaid; the slot's selection is swallowed.
        @available(iOS 26.0, *)
        @ViewBuilder private func modernTabBar() -> some View {
            ZStack(alignment: .bottom) {
                TabView(selection: modernTabSelection) {
                    let carbsRequiredBadge: String? = carbsRequiredBadgeValue

                    NavigationStack { mainView() }
                        .tabItem { Label("", systemImage: "chart.xyaxis.line").accessibilityLabel(Text("Main")) }
                        .badge(carbsRequiredBadge).tag(0)

                    NavigationStack { History.RootView(resolver: resolver) }
                        .tabItem { Label("", systemImage: historySFSymbol).accessibilityLabel(Text("History")) }.tag(1)

                    Spacer()
                        // nbsp title + empty image: invisible item that still
                        // holds a full-width slot for the overlaid button
                        .tabItem { Label {
                            Text(String(repeating: "\u{00A0}", count: 12))
                        } icon: {
                            Image(uiImage: UIImage())
                        } }
                        .tag(RootView.treatmentTabTag)

                    NavigationStack { Adjustments.RootView(resolver: resolver) }
                        .tabItem {
                            Label(
                                "",
                                systemImage: "slider.horizontal.2.gobackward"
                            ).accessibilityLabel(Text("Adjustments")) }.tag(2)

                    NavigationStack(path: self.$settingsPath) {
                        Settings.RootView(resolver: resolver) }
                        .environment(settingsSearchHighlight)
                        .tabItem { Label(
                            "",
                            systemImage: "gear"
                        ).accessibilityLabel(Text("Settings")) }.tag(3)
                }
                .tint(Color.tabBar)

                // fixed distance from the physical screen bottom; immune to
                // safe-area changes (keyboard, accessories)
                GeometryReader { geo in
                    treatmentButton
                        .position(treatmentButtonPosition(in: geo))
                }
                .ignoresSafeArea(.all, edges: .bottom)
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .blur(radius: state.waitForSuggestion ? 8 : 0)
            .onChange(of: selectedTab) {
                if selectedTab != 3, !settingsPath.isEmpty {
                    settingsPath = NavigationPath()
                }
            }
        }

        /// System bars laid out vertically (the tab bar on iPhone Duo) add side safe-area
        /// insets instead of a bottom one; the button then takes the rail's dead slot
        /// rather than floating over the content. Trio's iPhone layout is otherwise
        /// portrait-only, so other iPhones have no side insets and keep the bottom bar.
        private func treatmentButtonPosition(in geo: GeometryProxy) -> CGPoint {
            let insets = geo.safeAreaInsets
            guard UIDevice.current.userInterfaceIdiom == .phone, insets.leading + insets.trailing > 0 else {
                return CGPoint(x: geo.size.width / 2, y: geo.size.height - 52)
            }
            // rail centre is 48 pt in from the screen edge, the dead slot 156 pt up
            let x = insets.trailing > 0 ? geo.size.width + insets.trailing - 48 : 48 - insets.leading
            return CGPoint(x: x, y: geo.size.height - 156)
        }

        private var modernTabSelection: Binding<Int> {
            Binding(
                get: { selectedTab },
                set: { newValue in
                    if newValue == RootView.treatmentTabTag {
                        let previous = selectedTab
                        selectedTab = newValue
                        DispatchQueue.main.async {
                            selectedTab = previous
                        }
                    } else {
                        selectedTab = newValue
                    }
                }
            )
        }

        private var treatmentButton: some View {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(Color.tabBar)
                .padding(.vertical, 2)
                .padding(.horizontal, 24)
                .contentShape(Rectangle())
                .onTapGesture {
                    state.showModal(for: .treatmentView)
                }
                .onLongPressGesture(minimumDuration: 0.5) {
                    guard !trioOnWatch.status.replacesLoopRing, state.enableQuickPickTreatments else { return }
                    let impactHeavy = UIImpactFeedbackGenerator(style: .heavy)
                    impactHeavy.impactOccurred()
                    Task {
                        await state.loadQuickPickTreatmentSuggestions()
                        if state.quickPickBolusSuggestions.isEmpty, state.quickPickCarbSuggestions.isEmpty {
                            showQuickPickTreatmentsNoHistory = true
                        } else {
                            showQuickPickTreatmentsPicker = true
                        }
                    }
                }
                .accessibilityLabel(Text("Add Treatment"))
                .accessibilityAddTraits(.isButton)
                // the tap/long-press gestures are invisible to VoiceOver; expose both
                .accessibilityAction {
                    state.showModal(for: .treatmentView)
                }
                .accessibilityAction(named: Text("Quick Pick Treatments")) {
                    guard !trioOnWatch.status.replacesLoopRing, state.enableQuickPickTreatments else { return }
                    Task {
                        await state.loadQuickPickTreatmentSuggestions()
                        if state.quickPickBolusSuggestions.isEmpty, state.quickPickCarbSuggestions.isEmpty {
                            showQuickPickTreatmentsNoHistory = true
                        } else {
                            showQuickPickTreatmentsPicker = true
                        }
                    }
                }
        }

        private var carbsRequiredBadgeValue: String? {
            guard let carbsRequired = state.enactedAndNonEnactedDeterminations.first?.carbsRequired,
                  state.showCarbsRequiredBadge
            else {
                return nil
            }
            let carbsRequiredDecimal = Decimal(carbsRequired)
            if carbsRequiredDecimal > state.settingsManager.settings.carbsRequiredThreshold {
                let numberAsNSNumber = NSDecimalNumber(decimal: carbsRequiredDecimal)
                return (Formatter.decimalFormatterWithTwoFractionDigits.string(from: numberAsNSNumber) ?? "") + " g"
            }
            return nil
        }

        @ViewBuilder private func legacyTabBar() -> some View {
            ZStack(alignment: .bottom) {
                TabView(selection: $selectedTab) {
                    let carbsRequiredBadge: String? = {
                        guard let carbsRequired = state.enactedAndNonEnactedDeterminations.first?.carbsRequired,
                              state.showCarbsRequiredBadge
                        else {
                            return nil
                        }
                        let carbsRequiredDecimal = Decimal(carbsRequired)
                        if carbsRequiredDecimal > state.settingsManager.settings.carbsRequiredThreshold {
                            let numberAsNSNumber = NSDecimalNumber(decimal: carbsRequiredDecimal)
                            return (Formatter.decimalFormatterWithTwoFractionDigits.string(from: numberAsNSNumber) ?? "") + " g"
                        }
                        return nil
                    }()

                    NavigationStack { mainView() }
                        .tabItem { Label("Main", systemImage: "chart.xyaxis.line") }
                        .badge(carbsRequiredBadge).tag(0)

                    NavigationStack { History.RootView(resolver: resolver) }
                        .tabItem { Label("History", systemImage: historySFSymbol) }.tag(1)

                    Spacer()

                    NavigationStack { Adjustments.RootView(resolver: resolver) }
                        .tabItem {
                            Label(
                                "Adjustments",
                                systemImage: "slider.horizontal.2.gobackward"
                            ) }.tag(2)

                    NavigationStack(path: self.$settingsPath) {
                        Settings.RootView(resolver: resolver) }
                        .environment(settingsSearchHighlight)
                        .tabItem { Label(
                            "Settings",
                            systemImage: "gear"
                        ) }.tag(3)
                }
                .tint(Color.tabBar)

                treatmentButton
            }.ignoresSafeArea(.keyboard, edges: .bottom).blur(radius: state.waitForSuggestion ? 8 : 0)
                .onChange(of: selectedTab) {
                    // reset only when leaving Settings; programmatic pushes survive the switch
                    if selectedTab != 3, !settingsPath.isEmpty {
                        settingsPath = NavigationPath()
                    }
                }
        }

        var body: some View {
            ZStack(alignment: .center) {
                tabBar()

                if state.waitForSuggestion {
                    CustomProgressView(text: String(localized: "Updating IOB...", comment: "Progress text when updating IOB"))
                }

                if watchStartDrag.isActive {
                    TrioOnWatchStartOverlay(
                        drag: watchStartDrag,
                        model: trioOnWatch,
                        reading: watchCardReading,
                        ring: { glucoseRing },
                        onEnd: { showTrioOnWatch = true }
                    )
                }
            }
            .onChange(of: watchRequests?.requests.last?.id) {
                // a bolus or carbs just went to the watch: Home shows how far they got
                if let request = watchRequests?.requests.last, request.isRunning,
                   request.adjustmentKind == nil { selectedTab = 0 }
            }
            .onChange(of: watchRequests?.problem?.id) { _, id in showWatchRequestProblem = id != nil }
            .alert(
                watchRequests?.problem?.title ?? "",
                isPresented: $showWatchRequestProblem,
                presenting: watchRequests?.problem
            ) { request in
                Button(String(localized: "OK"), role: .cancel) { watchRequests?.dismiss(request.id) }
            } message: { request in
                Text(request.problem ?? "")
            }
            .sheet(isPresented: $showQuickPickTreatmentsPicker) {
                QuickPickTreatmentsView(
                    bolusSuggestions: state.quickPickBolusSuggestions,
                    carbSuggestions: state.quickPickCarbSuggestions,
                    onEnact: { bolusAmount, carbAmount in
                        await state.enactQuickPickTreatment(bolusAmount: bolusAmount, carbAmount: carbAmount)
                    },
                    isPresented: $showQuickPickTreatmentsPicker
                )
            }
            .alert(
                String(localized: "Start Trio on Watch?", comment: "Drag-to-watch Start confirmation title"),
                isPresented: $watchStartDrag.isConfirming
            ) {
                Button(String(localized: "Start", comment: "Drag-to-watch Start confirmation button")) {
                    Task { await watchStartDrag.handOff(model: trioOnWatch) }
                }
                Button(String(localized: "Cancel"), role: .cancel) {
                    withAnimation(.spring(duration: 0.3)) { watchStartDrag.reset() }
                }
            } message: {
                Text(TrioOnWatchStartDrag.confirmationText(kind: trioOnWatch.status.pumpKind))
            }
            .alert(
                String(
                    localized: "No treatment history yet",
                    comment: "Alert title when no quick-pick treatments history exists"
                ),
                isPresented: $showQuickPickTreatmentsNoHistory
            ) {
                Button(String(localized: "OK"), role: .cancel) {}
            } message: {
                Text(String(
                    localized: "Quick-Pick Treatments learns from your manual boluses and carb entries over time. Once you've logged a few, it will suggest amounts based on what you typically enter at this time of day.",
                    comment: "Alert body explaining that quick-pick treatments history is empty"
                ))
            }
        }
    }
}

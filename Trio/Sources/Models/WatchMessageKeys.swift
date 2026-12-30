enum WatchMessageKeys {
    // Request/Response Keys
    static let date = "date"
    static let units = "units"
    static let requestWatchUpdate = "requestWatchUpdate"
    static let watchState = "watchState"
    static let acknowledged = "acknowledged"
    static let ackCode = "ackCode"
    static let message = "message"

    // Treatment Keys
    static let bolus = "bolus"
    static let carbs = "carbs"
    /// Units given without the pump. Its own key, so it can never be taken for a pump bolus.
    static let externalInsulin = "externalInsulin"
    static let cancelBolus = "cancelBolus"
    static let bolusCanceled = "bolusCanceled"
    static let bolusProgress = "bolusProgress"
    static let activeBolusAmount = "activeBolusAmount"
    static let deliveredAmount = "deliveredAmount"
    static let bolusProgressTimestamp = "bolusProgressTimestamp"
    /// Bolus safety checks (`BolusSafetyCheck` raw values) the user confirmed on the Watch to bolus through
    static let overriddenBolusChecks = "overriddenBolusChecks"
    /// When the phone asked the Watch to confirm a bolus past a safety check, on the phone's clock, sent back unchanged
    static let bolusOverrideIssuedAt = "bolusOverrideIssuedAt"

    // Recommendation Keys
    static let requestBolusRecommendation = "requestBolusRecommendation"
    static let recommendedBolus = "recommendedBolus"

    // Override Keys
    static let cancelOverride = "cancelOverride"
    static let activateOverride = "activateOverride"

    // Temp Target Keys
    static let cancelTempTarget = "cancelTempTarget"
    static let activateTempTarget = "activateTempTarget"

    // Watch State Data Keys
    static let currentGlucose = "currentGlucose"
    static let currentGlucoseColorString = "currentGlucoseColorString"
    static let trend = "trend"
    static let delta = "delta"
    static let iob = "iob"
    static let cob = "cob"
    static let lastLoopTime = "lastLoopTime"
    static let lastLoopDate = "lastLoopDate"
    static let glucoseValues = "glucoseValues"
    static let minYAxisValue = "minYAxisValue"
    static let maxYAxisValue = "maxYAxisValue"
    static let overridePresets = "overridePresets"
    static let tempTargetPresets = "tempTargetPresets"

    // Treatment markers on the glucose chart: epoch-second timestamps of the last 24 h, times only.
    static let chartBoluses = "chartBoluses"
    static let chartSMBs = "chartSMBs"
    static let chartCarbs = "chartCarbs"
    /// Units and grams, parallel to the times above.
    static let chartBolusAmounts = "chartBolusAmounts"
    static let chartSMBAmounts = "chartSMBAmounts"
    static let chartCarbAmounts = "chartCarbAmounts"
    /// Each loop's IOB, COB and time over the last 24 h, for the chart's scrub line: parallel arrays, same length.
    static let chartIob = "chartIob"
    static let chartCob = "chartCob"
    static let chartIobCobDates = "chartIobCobDates"

    // Limits and Settings Keys
    static let maxBolus = "maxBolus"
    static let maxCarbs = "maxCarbs"
    static let maxFat = "maxFat"
    static let maxProtein = "maxProtein"
    static let bolusIncrement = "bolusIncrement"
    static let confirmBolusFaster = "confirmBolusFaster"
    static let watchUsageMode = "watchUsageMode"

    static let lowGlucoseLimit = "lowGlucoseLimit"
    static let highGlucoseLimit = "highGlucoseLimit"

    static let complicationCornerValue = "complicationCornerValue"
    static let complicationSecondaryValue = "complicationSecondaryValue"
    static let complicationStaleMinutes = "complicationStaleMinutes"
    static let complicationColorMode = "complicationColorMode"
    static let complicationRingStops = "complicationRingStops"

    // Notification Actions
    static let snoozeDuration = "snoozeDuration"
    static let snoozeUntilDate = "snoozeUntilDate"

    // Forecast
    static let showForecastWatch = "showForecastWatch"
    /// Whether the watch's own urgent low alarm should use Critical Alerts.
    static let useCriticalAlertsWatch = "useCriticalAlertsWatch"
    /// Latest CGM export for the watch's own sensor link; can be absent while the phone is starting.
    static let watchSensorConfiguration = "watchSensorConfiguration"
    /// The CGM's Read on Apple Watch; independent of whether the phone's CGM manager is loaded yet.
    static let watchReadsSensor = "watchReadsSensor"
    static let watchNightscout = "watchNightscout"
    /// Watch to phone, as application context: the watch's battery for the device status.
    static let watchBattery = "watchBattery"
    /// Phone to watch: Settings › Apple Watch › Watch Battery to Nightscout.
    static let watchBatteryToNightscout = "watchBatteryToNightscout"
    /// mg/dL bounds, target and color scheme the watch colors its own readings by.
    static let glucoseRangeLow = "glucoseRangeLow"
    static let glucoseRangeHigh = "glucoseRangeHigh"
    static let glucoseRangeTarget = "glucoseRangeTarget"
    static let glucoseColorScheme = "glucoseColorScheme"
    /// mg/dL of the phone's glucose alarms that are on, the most cautious of each; 0: none.
    static let glucoseAlarmUrgentLow = "glucoseAlarmUrgentLow"
    static let glucoseAlarmLow = "glucoseAlarmLow"
    static let glucoseAlarmHigh = "glucoseAlarmHigh"
    static let isForecastCone = "isForecastCone"
    static let forecastData = "forecastData"
    static let forecastStartDate = "forecastStartDate"
    static let forecastConeMin = "forecastConeMin"
    static let forecastConeMax = "forecastConeMax"
    static let forecastLines = "forecastLines"
    /// Trio on Watch's push token, watch to phone (`AppleWatchManager.storeWatchPushToken`).
    static let watchPushToken = "watchPushToken"
}

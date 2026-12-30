import Foundation

struct PumpSettings: JSON {
    let insulinActionCurve: Decimal
    let maxBolus: Decimal
    let maxBasal: Decimal
}

extension PumpSettings {
    private enum CodingKeys: String, CodingKey {
        case insulinActionCurve = "insulin_action_curve"
        case maxBolus
        case maxBasal
    }
}

extension PumpSettings {
    /// External insulin counts up to this many times the max bolus.
    static let maxExternalFactor: Decimal = 3
}

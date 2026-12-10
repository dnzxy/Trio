import Foundation
import TesseraKit

/// Where Trio meets the TesseraKit device layer.
///
/// Nothing calls this yet. The device layer still runs on LoopKit through
/// `DeviceDataManager`; drivers move over one at a time, and each one is
/// registered here when it does.
enum TesseraDevices {
    /// Every pump and CGM driver that has been moved to TesseraKit.
    static func makeRegistry() -> DeviceRegistry {
        DeviceRegistry()
    }
}

extension InsulinAmount {
    /// A Trio amount in units as whole milliunits, rounded down so the
    /// result is never more insulin than was asked for. `nil` for a negative
    /// amount or one too large to represent.
    init?(flooringTrioUnits units: Decimal) {
        guard units >= 0 else { return nil }
        var scaled = units * 1000
        var floored = Decimal()
        NSDecimalRound(&floored, &scaled, 0, .down)
        guard floored <= Decimal(Int32.max) else { return nil }
        self.init(milliunits: NSDecimalNumber(decimal: floored).intValue)
    }
}

extension InsulinRate {
    /// A Trio rate in units per hour as whole milliunits per hour, rounded
    /// down. `nil` for a negative rate or one too large to represent.
    init?(flooringTrioUnitsPerHour unitsPerHour: Decimal) {
        guard unitsPerHour >= 0 else { return nil }
        var scaled = unitsPerHour * 1000
        var floored = Decimal()
        NSDecimalRound(&floored, &scaled, 0, .down)
        guard floored <= Decimal(Int32.max) else { return nil }
        self.init(milliunitsPerHour: NSDecimalNumber(decimal: floored).intValue)
    }
}

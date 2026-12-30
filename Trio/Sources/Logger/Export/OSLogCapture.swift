import Foundation
import OSLog

enum OSLogCapture {
    // Kit subsystems per pluginIdentifier; Trio's own and LoopKit's mirror duplicate lines already in the file
    static let subsystems: [String: [String]] = [
        "Omni": ["com.loopkit.OmnipodKit", "OmnipodKitPlugin", "com.ps2.rileylink"],
        "Minimed500": ["com.loopkit.MinimedKit", "com.randallknutson.OmniBLE", "com.ps2.rileylink"],
        "Dana": ["com.randallknutson.DanaKit"],
        "Medtrum": ["org.nightscout.MedtrumKit"],
        "EversenseKit": ["org.nightscout.EversenseKit"],
        "AccuChek": ["com.bastiaanv.AccuChekKit"],
        "G6SensorKit": ["org.nightscout.G6SensorKit"],
        "G7CGMManager": ["org.loopkit.G7SensorKit", "org.loopkit.G7SensorKitUI", "org.loopkit.G7SensorPlugin"],
        "LibreTransmitterManagerV3": ["com.loopkit.LibreTransmitter", "com.loopkit.libre"],
        "LibreLoopCGMManager": ["org.loopkit.LibreLoop"],
        "SyaiCGMManager": ["org.loopkit.SyaiKit"],
        "DexShareClient": ["com.loopkit.ShareClient"]
    ]

    static func lines(sources: [String: String], in window: DateInterval) -> [LogLine] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let entries = try store.getEntries(
                at: store.position(date: window.start),
                matching: NSPredicate(format: "subsystem IN %@", Array(sources.keys))
            )
            var lines: [LogLine] = []
            for case let entry as OSLogEntryLog in entries {
                if entry.date > window.end || Task.isCancelled { break }
                guard let source = sources[entry.subsystem] else { continue }
                lines.append(LogLine(
                    date: entry.date,
                    source: source,
                    text: "[trace] [\(entry.category)] \(entry.composedMessage)"
                ))
            }
            return lines
        } catch {
            warning(.lifecycle, "Reading Bluetooth traces failed", error: error)
            return []
        }
    }
}

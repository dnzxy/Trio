import Foundation

/// What the watch's Start screen shows before the user confirms. The phone answers a live query with them.
struct WatchLoanStartFacts: Codable, Equatable {
    static let queryKey = "watchLoanStartFactsQuery"
    static let replyKey = "watchLoanStartFacts"

    var override: WatchLoanSnapshot.Adjustment?
    var tempTarget: WatchLoanSnapshot.Adjustment?
    var podEndsAt: Date?
    var sensorEndsAt: Date?
    /// Nil from a phone build that doesn't send it.
    var pumpKind: WatchLoanPumpKind? = nil

    static func isQuery(_ payload: [String: Any]) -> Bool {
        payload[queryKey] != nil
    }
}

/// What the loan's texts call the pump. Each kind has its own wording: a pod stops when another device takes it,
/// and a patch or a pump may not.
enum WatchLoanPumpKind: String, Codable {
    case pod
    case patch
    case pump

    /// From a pump manager's `pluginIdentifier`. With none, a pod.
    init(pluginIdentifier: String?) {
        switch pluginIdentifier {
        case nil: self = .pod
        case "Medtrum": self = .patch
        case let identifier? where identifier.hasPrefix("Omni"): self = .pod
        default: self = .pump
        }
    }

    func text(
        pod: @autoclosure () -> String,
        patch: @autoclosure () -> String,
        pump: @autoclosure () -> String
    ) -> String {
        switch self {
        case .pod: return pod()
        case .patch: return patch()
        case .pump: return pump()
        }
    }
}

import Foundation

/// The lid and display can change without moving the end of an active session.
struct AwakeSession: Equatable, Sendable {
    enum EndCondition: Equatable, Sendable {
        case manual
        case deadline(Date)
        case applicationExit(bundleID: String, name: String)
        case transferComplete([URL])
    }

    var end: EndCondition
    var keepDisplayAwake: Bool
    var allowClosedLid: Bool

    var deadline: Date? {
        if case .deadline(let date) = end { return date }
        return nil
    }

    static func remaining(until deadline: Date, at now: Date) -> String {
        let minutes = max(0, Int(ceil(deadline.timeIntervalSince(now) / 60)))
        if minutes < 60 { return "\(minutes) min" }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }
}

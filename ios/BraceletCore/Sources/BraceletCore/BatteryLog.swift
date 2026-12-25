import Foundation

/// One discharge: from unplugging until the next recharge.
public struct BatteryCycle: Codable, Equatable, Identifiable {
    public var start: Date
    /// Last measurement received on battery.
    public var end: Date
    public var startPercent: Int
    public var endPercent: Int
    public var id: Date { start }
    public var duration: TimeInterval { end.timeIntervalSince(start) }
    public var used: Int { max(startPercent - endPercent, 0) }
}

/// History of cycles. The percentage is an estimate based on voltage.
public struct BatteryLog: Codable, Equatable {
    /// Oldest first.
    public private(set) var cycles: [BatteryCycle] = []
    /// The last cycle is still running.
    public private(set) var isOpen = false

    /// A rise in level that reveals a recharge done out of the iPhone's range.
    static let rechargeJump = 10
    /// With no measurement for this long, what happened is unknown (off, recharged): new cycle.
    static let maximumGap: TimeInterval = 12 * 3600
    /// A cycle counts in the average from this drop and this duration on.
    static let minimumUsed = 20
    static let minimumDuration: TimeInterval = 3600

    public init() {}

    public var current: BatteryCycle? { isOpen ? cycles.last : nil }
    public var past: [BatteryCycle] { isOpen ? Array(cycles.dropLast()) : cycles }

    /// A measurement received while the band runs on battery.
    public mutating func record(percent: Int, at date: Date) {
        if let last = current, percent < last.endPercent + Self.rechargeJump,
           date.timeIntervalSince(last.end) <= Self.maximumGap {
            guard date >= last.end else { return }
            cycles[cycles.count - 1].end = date
            cycles[cycles.count - 1].endPercent = percent
        } else {
            close()
            cycles.append(BatteryCycle(start: date, end: date, startPercent: percent, endPercent: percent))
            isOpen = true
        }
    }

    /// The band is plugged in, or the history is cut: the cycle is over.
    public mutating func close() {
        guard isOpen else { return }
        isOpen = false
        // Simply unplugging for a few minutes is not a cycle.
        if let last = cycles.last, last.duration < 600, last.used < 5 { cycles.removeLast() }
        if cycles.count > 500 { cycles.removeFirst(cycles.count - 500) }
    }

    private var measured: [BatteryCycle] {
        cycles.filter { $0.used >= Self.minimumUsed && $0.duration >= Self.minimumDuration }
    }
    /// Number of cycles long enough to count (the current one included).
    public var measuredCount: Int { measured.count }

    /// Estimated average duration from 100% to 0%; long cycles weigh more. nil without enough measurements.
    public var fullChargeDuration: TimeInterval? {
        let used = measured.reduce(0) { $0 + $1.used }
        return used > 0 ? measured.reduce(0) { $0 + $1.duration } * 100 / Double(used) : nil
    }

    public var remaining: TimeInterval? {
        guard let full = fullChargeDuration, let current else { return nil }
        return full * Double(current.endPercent) / 100
    }
}

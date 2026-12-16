import Foundation

/// Calms the range readout. The raw projection (remaining kWh / rolling Wh/mi) moves a mile or two a minute
/// at the start of a drive as the window fills; the car's own estimate barely moves. Two stages:
/// an EMA on the raw value, then a deadband so the shown number only changes once the smoothed value has
/// drifted `deadbandMi` from it. A long gap (new drive, reconnect, overnight charge) jumps straight to the
/// raw value instead of easing in from a stale one.
public struct RangeSmoother: Sendable, Equatable {
    public var timeConstant: TimeInterval
    public var deadbandMi: Double
    public var resetAfter: TimeInterval
    public private(set) var smoothed: Double?
    public private(set) var shown: Double?
    private var lastAt: Date?

    public init(timeConstant: TimeInterval = 120, deadbandMi: Double = 1.5, resetAfter: TimeInterval = 600) {
        self.timeConstant = timeConstant
        self.deadbandMi = deadbandMi
        self.resetAfter = resetAfter
    }

    /// Feed the raw projection; returns the value to display (rounded to whole miles).
    @discardableResult
    public mutating func update(_ raw: Double?, at t: Date) -> Double? {
        guard let raw, raw.isFinite, raw >= 0 else { return shown }
        if let s = smoothed, let l = lastAt, t.timeIntervalSince(l) <= resetAfter {
            let dt = max(0, t.timeIntervalSince(l))
            smoothed = s + (1 - exp(-dt / max(timeConstant, 1))) * (raw - s)
        } else {
            smoothed = raw
            shown = nil
        }
        lastAt = t
        if let s = smoothed, shown == nil || abs(s - shown!) >= deadbandMi { shown = s.rounded() }
        return shown
    }

    public mutating func reset() { smoothed = nil; shown = nil; lastAt = nil }
}

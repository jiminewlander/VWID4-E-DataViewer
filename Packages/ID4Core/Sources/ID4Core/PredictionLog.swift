import Foundation

/// Writes what the app predicted into the raw session log, so a drive can be scored afterwards against
/// what the car used. Three kinds of `PRED` line, all `key=value`, "-" for missing:
///
/// - `start`: once per connection, when the car first moves. The range shown, and the Trip model's Wh/mi
///   at a spread of speeds (`m25=...`). The model is linear in distance, so that curve is its answer for any
///   destination: a normal drive with nothing entered can still be scored at its real distance and speed.
/// - `tick`: every mile, the same range numbers plus the live arrival estimate when a trip is tracked.
/// - `trip` / `trip-end`: the inputs and projection of a trip the driver asked to track.
///
/// Holds no location. Pure bookkeeping: the caller owns the log and passes lines on.
public struct PredictionRecorder: Sendable {
    public static let curveMph: [Double] = [15, 25, 35, 45, 55, 65, 75]
    public static let tickMi = 1.0
    /// `start` waits for a fresh 2AB8 and pack temperature, but not for longer than this.
    public static let maxWaitMi = 0.3

    /// What the app is showing right now.
    public struct Now: Sendable {
        public var driveDistanceMi: Double
        public var speedKph: Double?
        public var socPercent: Double?
        public var remainingKWh: Double?
        /// `remainingKWh` is the car's own 2AB8 reading, not SoC x a constant.
        public var remainingFromCar: Bool
        public var shownRangeMi: Double?
        public var rawRangeMi: Double?
        public var rollingWhPerMi: Double?
        public var cabinKW: Double?

        public init(energy e: EnergyModel, shownRangeMi: Double?) {
            driveDistanceMi = e.driveDistanceMi
            speedKph = e.latest[.speedKph]
            socPercent = e.latest[.socPercent]
            remainingKWh = e.remainingKWh
            remainingFromCar = e.remainingIsFromCar
            self.shownRangeMi = shownRangeMi
            rawRangeMi = e.projectedRangeMi()
            rollingWhPerMi = e.rollingWhPerMi(miles: 30)
            cabinKW = e.liveCabinKW
        }
    }

    private var startPending = true
    private var tripPending = true
    private var armedAtMi: Double?
    private var lastTickMi: Double = 0

    public init() {}

    /// New connection (= new log file) or new drive: log a fresh `start`, and the tracked trip again if any.
    public mutating func rearm() {
        startPending = true
        tripPending = true
        armedAtMi = nil
    }

    /// The driver started or updated a tracked trip. Logged with the next sample, so tapping Track before
    /// the car connects isn't lost.
    public mutating func tripChanged() { tripPending = true }

    /// Lines to log for this sample; usually none.
    /// - Parameters:
    ///   - input: the Trip model's inputs as the app would fill them in now (only its speed is replaced).
    ///   - arrivalSoC: live arrival estimate of the tracked trip.
    public mutating func update(_ n: Now, trip: TripTracker?, arrivalSoC: @autoclosure () -> Double?,
                                input: @autoclosure () -> TripInput, estimator: some TripEstimator) -> [String] {
        var out: [String] = []
        if tripPending {
            tripPending = false
            if let trip { out.append(Self.tripLine(trip)) }
        }
        let d = n.driveDistanceMi
        if startPending {
            let from = min(armedAtMi ?? d, d)   // min: the counter restarts at 0 with a new drive
            armedAtMi = from
            guard (n.speedKph ?? 0) > 1, n.socPercent != nil else { return out }
            let i = input()
            guard (n.remainingFromCar && i.batteryTempF != nil) || d - from >= Self.maxWaitMi else { return out }
            startPending = false
            lastTickMi = d
            out.append("start " + Self.common(n) + " " + Self.inputs(i) + " " + Self.curve(i, estimator))
        } else if d < lastTickMi {
            lastTickMi = d
        } else if d - lastTickMi >= Self.tickMi {
            lastTickMi = d
            var line = "tick " + Self.common(n)
            if let trip {
                line += " tdriven=\(f(trip.drivenMi, 2)) tleft=\(f(trip.remainingMi, 2))"
                    + " tarr=\(f(arrivalSoC(), 1)) tadapt=\(f(trip.adaptationFactor, 3))"
            }
            out.append(line)
        }
        return out
    }

    public static func tripEndLine(_ t: TripTracker, automatic: Bool = false) -> String {
        "trip-end tdriven=\(f(t.drivenMi, 2)) tleft=\(f(t.remainingMi, 2)) soc=\(f(t.currentSoCPercent, 1)) auto=\(automatic ? 1 : 0)"
    }

    // MARK: Formatting

    static func tripLine(_ t: TripTracker) -> String {
        "trip dist=\(f(t.distanceMi, 1)) mph=\(f(t.input.cruiseMph, 0)) tdriven=\(f(t.drivenMi, 2)) "
            + "soc=\(f(t.startSoCPercent, 1)) pkwh=\(f(t.projection.totalKWh, 3)) pwhmi=\(f(t.projection.whPerMi, 1)) "
            + "climb=\(f(t.input.netClimbM, 0)) parr=\(f(t.projectedArrivalSoC, 1)) punc=\(f(t.projection.uncertaintyPercent, 1)) " + inputs(t.input)
    }

    private static func common(_ n: Now) -> String {
        "d=\(f(n.driveDistanceMi, 2)) soc=\(f(n.socPercent, 1)) kwh=\(f(n.remainingKWh, 3)) "
            + "src=\(n.remainingFromCar ? "2AB8" : "soc") rng=\(f(n.shownRangeMi, 0)) rngraw=\(f(n.rawRangeMi, 1)) "
            + "roll=\(f(n.rollingWhPerMi, 1)) cabin=\(f(n.cabinKW, 2))"
    }

    private static func inputs(_ i: TripInput) -> String {
        "tF=\(f(i.outsideTempF, 1)) head=\(f(i.headwindMph, 1)) omni=\(f(i.undirectedWindMph, 1)) "
            + "hvac=\(f(i.hvacOn ? i.hvacKW : 0, 2)) rho=\(f(i.airDensityRatio, 3)) packF=\(f(i.batteryTempF, 1))"
    }

    private static func curve(_ i: TripInput, _ estimator: some TripEstimator) -> String {
        curveMph.map { mph in
            var x = i
            x.cruiseMph = mph
            x.distanceMi = 10   // any distance: Wh/mi doesn't depend on it
            return "m\(Int(mph))=\(f(estimator.estimate(x).whPerMi, 1))"
        }.joined(separator: " ")
    }
}

private func f(_ v: Double?, _ digits: Int) -> String {
    guard let v, v.isFinite else { return "-" }
    return String(format: "%.\(digits)f", v)
}

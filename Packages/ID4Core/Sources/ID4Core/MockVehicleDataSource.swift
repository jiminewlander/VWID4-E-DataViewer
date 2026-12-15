import Foundation

/// Synthetic ID.4 drive so the UI, energy model and logger run without the car.
/// Single consumer per stream (the app model). Values roughly match a 77 kWh ID.4 in winter.
public final class MockVehicleDataSource: VehicleDataSource, @unchecked Sendable {
    public let name = "Mock ID.4"
    private let lock = NSLock()
    private var sampleCont: AsyncStream<TelemetrySample>.Continuation?
    private var stateCont: AsyncStream<ConnectionState>.Continuation?
    private var task: Task<Void, Never>?
    private let hz: Double
    private let timeScale: Double
    private let startSoCPercent: Double

    /// - Parameter timeScale: >1 fast-forwards the simulated clock (handy for filling the energy graph).
    /// - Parameter startSoCPercent: lets a simulated trip preview hand off to the live mock seamlessly.
    public init(hz: Double = 4, timeScale: Double = 1, startSoCPercent: Double = 68) {
        self.hz = hz
        self.timeScale = timeScale
        self.startSoCPercent = startSoCPercent
    }

    public func samples() -> AsyncStream<TelemetrySample> {
        AsyncStream { c in lock.withLock { sampleCont = c } }
    }

    public func connectionStates() -> AsyncStream<ConnectionState> {
        AsyncStream { c in
            lock.withLock { stateCont = c }
            c.yield(.idle)
        }
    }

    public func start() async {
        await stop()
        lock.withLock { stateCont }?.yield(.streaming(name: name))
        let hz = self.hz, timeScale = self.timeScale, soc = startSoCPercent
        let t = Task { [weak self] in
            var sim = DriveSimulator(socPercent: soc)
            var simTime = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(1_000_000_000 / hz))
                let dt = timeScale / hz
                simTime += dt
                let s = sim.step(dt: dt, at: simTime)
                guard let self else { return }
                self.lock.withLock { self.sampleCont }?.yield(s)
            }
        }
        lock.withLock { task = t }
    }

    public func stop() async {
        let t = lock.withLock { () -> Task<Void, Never>? in let t = task; task = nil; return t }
        t?.cancel()
        lock.withLock { stateCont }?.yield(.idle)
    }
}

/// Deterministic-ish drive: cruise with slow speed swings, periodic stops, regen on decel.
struct DriveSimulator {
    var t: Double = 0
    var speedMph: Double = 0
    var socPercent: Double = 68
    var odometerKm: Double = 18_342
    let usableKWh = EnergyModel.kWhPerFullSoC
    let outsideC = 1.0
    let hvacKW = 2.3

    mutating func step(dt: Double, at date: Date) -> TelemetrySample {
        t += dt
        // Target: ~55 mph +/- 12, with a 40 s stop every ~6 min.
        let cycle = t.truncatingRemainder(dividingBy: 360)
        let target = cycle > 320 ? 0 : 55 + 12 * sin(t / 45)
        let accel = max(-3, min(2, (target - speedMph) * 0.3))   // mph/s
        speedMph = max(0, speedMph + accel * dt)

        let v = speedMph * 0.44704                    // m/s
        let massKg = 2_150.0
        let aero = 0.5 * 1.25 * 0.28 * 2.36 * v * v * v // W, Cd 0.28, A 2.36 m^2
        let roll = 0.011 * massKg * 9.81 * v
        let inertial = massKg * accel * 0.44704 * v
        var wheelW = aero + roll + inertial
        wheelW = wheelW >= 0 ? wheelW / 0.88 : wheelW * 0.65   // drivetrain eff. / regen recovery
        wheelW = max(wheelW, -90_000)
        let auxW = hvacKW * 1000 + 250
        let packW = wheelW + auxW

        let voltage = 360 + socPercent * 0.5 - packW / 1000 * 0.12
        let current = packW / voltage

        socPercent -= packW * dt / 3600 / 1000 / usableKWh * 100
        odometerKm += v * dt / 1000

        let jitter = Double.random(in: -0.3...0.3)
        return TelemetrySample(timestamp: date, values: [
            .speedKph: speedMph * Units.kmPerMile,
            .packVoltage: voltage + jitter,
            .packCurrent: current,
            .socPercent: socPercent,
            .packTempMinC: 15.5,
            .packTempMaxC: 18.8,
            .hvacPowerKW: hvacKW,
            .outsideTempC: outsideC,
            .odometerKm: odometerKm,
            .lowVoltageBattery: 14.4,
        ])
    }
}

import Foundation

/// Turns battery tests into what an owner wants to know: is it OK, is it changing, what should I do?
///
/// The only official number here is VW's 70% capacity warranty limit. The cell guideline is ours, taken from
/// used-EV testers (Generational: median car 8 mV, above 50 mV "requires investigation"; Midtronics: 10-20 mV
/// is healthy, 50-100 mV a red flag). The UI has to label it as a guideline.
public enum BatteryGuide {
    public static let spreadMV = 50.0
    /// Distance from the middle cell where the cell map turns red: half the spread guideline.
    public static let cellMV = 25.0
    public static let warrantyPercent = 70.0
    public static let nearWarrantyPercent = 75.0
    /// Usable energy of the 82 kWh pack when new.
    public static let newKWh = 77.0
    public static let newKWhCells = 96
    /// The one battery computer all of this was checked on (2023 ID.4 Pro).
    public static let checkedPartNumber = "0Z1915184J"

    /// Cells are only judged near rest: about C/10.
    static let restAmps = 20.0
    /// Below this the voltage curve is steep, so a harmless charge difference looks like a big spread.
    static let lowSoC = 20.0
    /// Below this the car's capacity estimate can read low.
    static let coldC = 10.0
    /// Tests closer together than this count as one: two runs in a row are not two pieces of evidence.
    static let separate: TimeInterval = 12 * 3600
    static let trendMinDays = 30.0
    static let trendSpreadMV = 10.0
    static let trendCellMV = 8.0
    static let trendKWh = 3.0
    public static let retestDays = 30.0
}

/// One battery test boiled down to the values worth keeping over years.
public struct BatteryReading: Sendable, Equatable, Identifiable {
    public struct Cell: Sendable, Equatable, Identifiable {
        public var number: Int
        public var volts: Double
        /// Distance from the middle (median) cell, corrected for load drifting while cells are read one by one.
        public var offsetMV: Double
        public var id: Int { number }
    }

    public var date: Date
    public var cells: [Cell]
    /// Highest minus lowest cell.
    public var spreadMV: Double?
    public var capacityKWh: Double?
    public var socPercent: Double?
    public var tempC: Double?
    public var peakAmps: Double?
    public var odometerKm: Double?
    public var partNumber: String?
    /// nil = not readable, which is not the same as none.
    public var faults: [DiagnosticTroubleCode]?
    public var stoppedEarly: String?
    /// Why the cells of this test can't be judged. nil = they can.
    public var cellProblem: String?

    public var id: Date { date }
    public var weakest: Cell? { cells.min { $0.offsetMV < $1.offsetMV } }
    public func cell(_ n: Int) -> Cell? { cells.first { $0.number == n } }

    /// Approximate share of the original capacity. nil for a pack other than the 96-cell one we know the size of.
    public var capacityPercent: Double? {
        guard cells.count == BatteryGuide.newKWhCells else { return nil }
        return capacityKWh.map { $0 / BatteryGuide.newKWh * 100 }
    }
    public var lowSoC: Bool { socPercent.map { $0 < BatteryGuide.lowSoC } ?? true }
    public var cold: Bool { tempC.map { $0 < BatteryGuide.coldC } ?? true }

    public init(_ r: BatteryProbeReport) {
        func values(_ did: String, _ field: String) -> [(pass: Int, at: Date, v: Double)] {
            r.results.filter { $0.step.did == did }.compactMap { x in x.value(field).map { (x.step.pass, x.at, $0) } }
        }
        date = r.startedAt
        stoppedEarly = r.stoppedEarly
        faults = r.faultCodes
        capacityKWh = r.capacityKWh
        socPercent = values("028C", "soc").last?.v
        odometerKm = values("295A", "odometer").last?.v
        let t = r.moduleTempsC
        tempC = t.isEmpty ? nil : t.reduce(0, +) / Double(t.count)
        peakAmps = values("1E3D", "current").map { abs($0.v) }.max()
        partNumber = r.results.last { $0.step.did == "F187" && $0.payload != nil }?.decoded

        // The car reports its highest and lowest cell from the same instant: the best spread there is, and
        // their midpoint shows how far the whole pack moved during a pass over the cells.
        let high = values("1E33", "volts"), low = values("1E34", "volts")
        var mid: [Int: (at: Date, v: Double)] = [:]
        var spreads: [Double] = []
        for h in high {
            guard let l = low.first(where: { $0.pass == h.pass }) else { continue }
            mid[h.pass] = (h.at, (h.v + l.v) / 2)
            spreads.append((h.v - l.v) * 1000)
        }

        var offsets: [Int: [Double]] = [:]
        for (pass, rows) in Dictionary(grouping: r.results.filter { $0.step.group == .cell }, by: { $0.step.pass }) {
            var xs: [(n: Int, v: Double)] = rows.compactMap { x in
                guard let n = x.step.index, let v = x.value("volts") else { return nil }
                var drift = 0.0
                if let a = mid[pass], let b = mid[pass + 1], b.at > a.at {
                    drift = (b.v - a.v) * x.at.timeIntervalSince(a.at) / b.at.timeIntervalSince(a.at)
                }
                return (n, v - drift)
            }
            guard let m = Self.median(xs.map(\.v)) else { continue }
            xs = xs.map { ($0.n, ($0.v - m) * 1000) }
            for x in xs { offsets[x.n, default: []].append(x.v) }
        }
        cells = r.cells.map { c in
            let o = offsets[c.number] ?? [0]
            return Cell(number: c.number, volts: c.volts, offsetMV: o.reduce(0, +) / Double(o.count))
        }
        if let s = Self.median(spreads) {
            spreadMV = s
        } else if cells.count > 1, let a = cells.map(\.offsetMV).min(), let b = cells.map(\.offsetMV).max() {
            spreadMV = b - a
        }

        if cells.isEmpty || spreadMV == nil {
            cellProblem = "No cell voltages were read."
        } else if let sum = r.cellSumV, let pack = r.packV, let amps = peakAmps {
            // A missing cell shifts the sum by about 1%.
            if cells.last?.number != cells.count || abs(sum - pack) > pack * 0.005 {
                cellProblem = "Some cells are missing from the reading."
            } else if amps > BatteryGuide.restAmps {
                cellProblem = "The battery was working too hard to compare cells. Turn the heat or AC off and try again."
            }
        } else {
            cellProblem = "The pack voltage or current couldn't be read, so the cells can't be checked."
        }
    }

    /// Close enough in temperature and charge that a difference means something.
    public func comparable(to o: BatteryReading) -> Bool {
        if date == o.date { return true }
        guard cellProblem == nil, o.cellProblem == nil, let t = tempC, let u = o.tempC,
              let s = socPercent, let v = o.socPercent else { return false }
        return abs(t - u) <= 8 && abs(s - v) <= 15
    }

    static func median(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted(), n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }
}

/// A fault code we can explain. Only add one with a source for that exact battery computer: VW's numbers are
/// internal to each module, so the same number elsewhere can mean something else.
public struct KnownBatteryFault: Sendable, Equatable {
    public var number: Int
    public var partNumbers: Set<String>
    public var title: String
    public var meaning: String
    public var seriousness: String
    public var workshopName: String

    public static let all = [
        // Same number, status and part number in an Audi Q4 VCDS scan: forum.vcds.de/t/vcds-beta-26-4-audi-q4/1550
        KnownBatteryFault(
            number: 42532, partNumbers: ["0Z1915184J"],
            title: "Communication timeout",
            meaning: "The battery computer lost contact for a while with another computer in the car. It is not a battery cell or capacity fault.",
            seriousness: "Minor. No visit needed for this alone.",
            workshopName: "U163F 00, No Communication with Application Server"),
    ]

    public static func find(_ number: Int, partNumber: String?) -> KnownBatteryFault? {
        guard let partNumber else { return nil }
        return all.first { $0.number == number && $0.partNumbers.contains(partNumber) }
    }
}

public struct BatteryFault: Sendable, Equatable, Identifiable {
    public var code: DiagnosticTroubleCode
    public var known: KnownBatteryFault?
    /// Tests that found this code, out of the tests whose fault list could be read.
    public var seenIn: Int
    public var testsRead: Int
    public var firstSeen: Date
    public var id: Int { code.number }
}

public struct BatteryVerdict: Sendable, Equatable {
    public enum Level: Int, Sendable { case healthy, incomplete, watch, dealer }
    public var level: Level
    public var reason: String
    public var nextStep: String
    /// Everything else worth saying, most important first.
    public var notes: [String] = []

    public var title: String {
        switch level {
        case .healthy: "Looks healthy"
        case .incomplete: "Not enough to tell yet"
        case .watch: "Keep an eye on it"
        case .dealer: "Talk to your dealer"
        }
    }
}

public struct BatteryTrend: Sendable, Equatable {
    public var summary: String
    /// Dates of the tests taken in conditions like the latest one.
    public var comparable: Set<Date>
    var concerns: [String] = []
}

public struct BatteryHealth: Sendable, Equatable {
    /// Oldest first.
    public var readings: [BatteryReading]
    /// The newest test whose cells can be judged. Verdict, cell map and trend are about this one.
    public var current: BatteryReading?
    public var verdict: BatteryVerdict
    public var trend: BatteryTrend
    /// nil = no test could read the fault list.
    public var faults: [BatteryFault]?

    public init(readings all: [BatteryReading]) {
        var seen = Set<Date>()   // a report copied in Files must not count twice
        readings = all.sorted { $0.date < $1.date }.filter { seen.insert($0.date).inserted }
        current = readings.last { $0.cellProblem == nil }
        let faultSource = readings.last { $0.faults != nil }
        let read = readings.filter { $0.faults != nil }
        faults = faultSource.map { src in
            src.faults!.map { code in
                let hits = read.filter { $0.faults!.contains { $0.number == code.number } }
                return BatteryFault(code: code, known: .find(code.number, partNumber: src.partNumber),
                                    seenIn: hits.count, testsRead: read.count, firstSeen: hits.first?.date ?? src.date)
            }
        }
        trend = Self.trend(readings, current)
        verdict = Self.judge(readings, current, faultSource, faults ?? [], trend)
    }

    public func isDue(now: Date) -> Bool {
        guard let last = current?.date else { return true }
        return now.timeIntervalSince(last) >= BatteryGuide.retestDays * 86400
    }

    // MARK: Verdict

    private struct Finding { var level: BatteryVerdict.Level; var reason: String; var next: String }

    private static func judge(_ readings: [BatteryReading], _ current: BatteryReading?, _ faultSource: BatteryReading?,
                              _ faults: [BatteryFault], _ trend: BatteryTrend) -> BatteryVerdict {
        guard let newest = readings.last else {
            return .init(level: .incomplete, reason: "No battery test yet.",
                         nextStep: "Turn the car on, stay in Park, and run the test. It takes about 20 seconds.")
        }
        let again = "Run the test again with the car on, in Park, and the heat or AC off."
        let retest = "One test isn't proof. Test again in a few days, at a similar charge and temperature."
        var found: [Finding] = []

        if let c = current {
            let earlier = readings.last { $0.cellProblem == nil && c.date.timeIntervalSince($0.date) >= BatteryGuide.separate }
            if let s = c.spreadMV, s > BatteryGuide.spreadMV {
                let mv = Int(s.rounded())
                if c.lowSoC {
                    found.append(.init(level: .incomplete,
                        reason: "The cells read \(mv) mV apart, but a low battery exaggerates that.",
                        next: "Charge above 30% and run the test again."))
                } else if let e = earlier, !e.lowSoC, (e.spreadMV ?? 0) > BatteryGuide.spreadMV {
                    found.append(.init(level: .dealer,
                        reason: "The cells were more than \(Int(BatteryGuide.spreadMV)) mV apart in two tests on separate days (\(mv) mV now).",
                        next: "Ask the dealer to check the high-voltage battery's cell balance, and show them these results."))
                } else {
                    found.append(.init(level: .watch, reason: "The cells are \(mv) mV apart. Most packs stay under 20 mV.", next: retest))
                }
            }
            if let p = c.capacityPercent {
                let shown = "about \(Int(p.rounded()))%"
                if p < BatteryGuide.nearWarrantyPercent, c.cold {
                    found.append(.init(level: .incomplete,
                        reason: "The car estimates \(shown) capacity, but a cold battery can read low.",
                        next: "Test again when the battery is warmer, for example after a longer drive."))
                } else if p < BatteryGuide.warrantyPercent {
                    if let e = earlier, !e.cold, let q = e.capacityPercent, q < BatteryGuide.warrantyPercent {
                        found.append(.init(level: .dealer,
                            reason: "The car has estimated its capacity below VW's 70% warranty limit in two tests on separate days (\(shown) now).",
                            next: "Ask the dealer for VW's own battery capacity test. Only that one counts for the warranty."))
                    } else {
                        found.append(.init(level: .watch, reason: "The car estimates \(shown) capacity, below VW's 70% warranty limit.", next: retest))
                    }
                } else if p < BatteryGuide.nearWarrantyPercent {
                    found.append(.init(level: .watch, reason: "The car estimates \(shown) capacity, close to VW's 70% warranty limit.",
                                       next: "Test monthly, and check when your battery warranty ends."))
                }
            } else if c.capacityKWh == nil {
                found.append(.init(level: .incomplete, reason: "The cells look even, but the capacity couldn't be read.", next: again))
            }
        } else {
            let why = newest.stoppedEarly.map { "The test stopped early: \($0)." } ?? newest.cellProblem ?? ""
            found.append(.init(level: .incomplete, reason: why, next: again))
        }

        if let src = faultSource, src.date >= (current?.date ?? .distantPast) {
            for f in faults {
                let name = f.known.map { "“\($0.title)”" } ?? "code \(f.code.code)"
                if f.code.warningLight {
                    found.append(.init(level: .dealer,
                        reason: "The battery computer has a fault that calls for a warning light: \(name).",
                        next: "Ask the dealer to read the battery module's fault codes, and give them the number."))
                } else if f.known == nil {
                    let before = readings.contains { r in
                        src.date.timeIntervalSince(r.date) >= BatteryGuide.separate
                            && (r.faults ?? []).contains { $0.number == f.code.number && $0.failingNow }
                    }
                    if f.code.failingNow, before {
                        found.append(.init(level: .dealer,
                            reason: "A fault this app can't explain was active in two tests on separate days: \(name).",
                            next: "Ask the dealer to read the battery module's fault codes, and give them the number."))
                    } else {
                        found.append(.init(level: .watch, reason: "The battery computer stored a fault this app can't explain: \(name).",
                            next: "Test again in a few days. If it's still there, have the dealer look the number up."))
                    }
                }
            }
        } else if current != nil {
            found.append(.init(level: .incomplete, reason: "The cells were read, but the fault codes weren't.", next: again))
        }
        found += trend.concerns.map {
            .init(level: .watch, reason: $0, next: "Keep testing monthly. If it continues, show your dealer this history.")
        }

        // Highest level wins; the first finding at that level is the headline.
        var v: BatteryVerdict
        if let worst = found.map(\.level.rawValue).max(), let i = found.firstIndex(where: { $0.level.rawValue == worst }) {
            let top = found.remove(at: i)
            v = .init(level: top.level, reason: top.reason, nextStep: top.next,
                      notes: found.sorted { $0.level.rawValue > $1.level.rawValue }.map(\.reason))
        } else {
            let c = current!   // no current always adds a finding above
            var text = "All \(c.cells.count) cells are within about \(Int((c.spreadMV ?? 0).rounded())) mV of each other"
            if let p = c.capacityPercent { text += ", with about \(Int(p.rounded()))% of the original capacity" }
            v = .init(level: .healthy, reason: text + ".", nextStep: "Nothing to do. Test again in about a month.")
        }
        if let c = current {
            if newest.date > c.date {
                v.notes.append("The latest test couldn't be used, so this is based on the one before. "
                    + (newest.stoppedEarly.map { "It stopped early: \($0)." } ?? newest.cellProblem ?? ""))
            }
            if c.cold, let t = c.tempC {
                v.notes.append("The battery was cold (\(Int(Units.cToF(t).rounded()))°F), so its capacity can read a little low.")
            }
            if c.partNumber != BatteryGuide.checkedPartNumber {
                v.notes.append("This app has only been checked on a 2023 ID.4 Pro. Your car has a different battery computer, so treat the result with care.")
            }
        }
        return v
    }

    // MARK: Trend

    private static func trend(_ readings: [BatteryReading], _ current: BatteryReading?) -> BatteryTrend {
        guard let current else { return .init(summary: "The trend starts with your first complete test.", comparable: []) }
        let like = readings.filter { $0.cellProblem == nil && $0.comparable(to: current) }
        // Newest of each cluster, so today's repeat runs count once and `current` is always the last entry.
        var groups: [BatteryReading] = []
        for r in like.reversed() where groups.last.map({ $0.date.timeIntervalSince(r.date) >= BatteryGuide.separate }) ?? true {
            groups.append(r)
        }
        groups.reverse()
        var out = BatteryTrend(summary: "", comparable: Set(like.map(\.date)))
        let days = current.date.timeIntervalSince(groups[0].date) / 86400
        guard groups.count >= 3, days >= BatteryGuide.trendMinDays else {
            let n = groups.count
            out.summary = "Too early to call a trend: \(n) test day\(n == 1 ? "" : "s") so far in similar conditions. "
                + "It takes at least 3, spread over a month or more."
            return out
        }
        // Start = median of up to the first 3; a change counts only if both of the last two tests show it.
        func change(_ f: (BatteryReading) -> Double?) -> (last: Double, previous: Double)? {
            let base = BatteryReading.median(groups.prefix(min(3, groups.count - 2)).compactMap(f))
            guard let base, let a = f(groups[groups.count - 1]), let b = f(groups[groups.count - 2]) else { return nil }
            return (a - base, b - base)
        }
        func amount(_ v: Double, _ d: Int = 0) -> String { String(format: "%.\(d)f", locale: Locale(identifier: "en_US_POSIX"), abs(v)) }
        if let c = change(\.spreadMV), min(c.last, c.previous) >= BatteryGuide.trendSpreadMV {
            out.concerns.append("The gap between the highest and lowest cell has grown by \(amount(c.last)) mV.")
        }
        if let n = current.weakest?.number, let c = change({ $0.cell(n)?.offsetMV }), max(c.last, c.previous) <= -BatteryGuide.trendCellMV {
            out.concerns.append("Cell \(n) has drifted \(amount(c.last)) mV further below the others.")
        }
        if let c = change(\.capacityKWh), max(c.last, c.previous) <= -BatteryGuide.trendKWh {
            out.concerns.append("The car's capacity estimate has dropped by \(amount(c.last, 1)) kWh.")
        }
        let span = days < 60 ? "\(Int(days.rounded())) days" : "\(Int((days / 30.4).rounded())) months"
        out.summary = out.concerns.isEmpty
            ? "Steady: no real change over \(span) and \(groups.count) test days in similar conditions."
            : out.concerns.joined(separator: " ")
        return out
    }
}

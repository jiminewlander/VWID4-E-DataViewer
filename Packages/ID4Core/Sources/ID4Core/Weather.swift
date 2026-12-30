import Foundation

public enum WeatherSource: String, Codable, Sendable {
    case openMeteo = "Open-Meteo"
    case nws = "NWS"
}

/// One hour of weather at a point. SI: °C, m/s at 10 m, hPa. Wind direction = where it blows FROM.
public struct WeatherSnapshot: Codable, Sendable, Equatable {
    public var time: Date
    public var temperatureC: Double
    public var windSpeedMps: Double
    public var windFromDeg: Double
    /// nil when the source has none (NWS); density then falls back to ISA pressure at elevation.
    public var surfacePressureHPa: Double?
    public var relativeHumidity: Double?
    public var cloudCoverPercent: Double?
    public var isDay: Bool?

    public init(time: Date, temperatureC: Double, windSpeedMps: Double, windFromDeg: Double,
                surfacePressureHPa: Double? = nil, relativeHumidity: Double? = nil,
                cloudCoverPercent: Double? = nil, isDay: Bool? = nil) {
        self.time = time
        self.temperatureC = temperatureC
        self.windSpeedMps = windSpeedMps
        self.windFromDeg = windFromDeg
        self.surfacePressureHPa = surfacePressureHPa
        self.relativeHumidity = relativeHumidity
        self.cloudCoverPercent = cloudCoverPercent
        self.isDay = isDay
    }

    /// Wind the car actually sees (10 m forecast × height factor).
    public var roadWindMps: Double { windSpeedMps * AirPhysics.windHeightFactor }

    /// 0...1 for the A/C solar term: daytime × clear sky. Unknown day/night = assume day.
    public var solarFraction: Double {
        guard isDay ?? true else { return 0 }
        return 1 - min(max((cloudCoverPercent ?? 50) / 100, 0), 1)
    }
}

/// Hourly forecast for one 0.1° grid cell.
public struct WeatherForecast: Codable, Sendable, Equatable {
    public var cell: WeatherCell
    public var source: WeatherSource
    public var fetchedAt: Date
    /// Ground elevation of the grid point, m (from the API), used for ISA pressure fallback.
    public var elevationM: Double?
    public var hours: [WeatherSnapshot]   // ascending by time

    public init(cell: WeatherCell, source: WeatherSource, fetchedAt: Date, elevationM: Double?, hours: [WeatherSnapshot]) {
        self.cell = cell
        self.source = source
        self.fetchedAt = fetchedAt
        self.elevationM = elevationM
        self.hours = hours.sorted { $0.time < $1.time }
    }

    /// Nearest hour to `date`, if one is within `tolerance`.
    public func snapshot(at date: Date, tolerance: TimeInterval = 90 * 60) -> WeatherSnapshot? {
        guard let best = hours.min(by: { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }),
              abs(best.time.timeIntervalSince(date)) <= tolerance else { return nil }
        return best
    }

    /// Mean conditions over a trip window (temps swing 30–40 °F a day in ABQ, so use the ETA hours,
    /// not departure). Scalar-mean wind speed (energy cares about magnitude), vector-mean direction.
    public func average(from start: Date, duration: TimeInterval) -> WeatherSnapshot? {
        let end = start.addingTimeInterval(max(duration, 0))
        var window = hours.filter { $0.time >= start.addingTimeInterval(-30 * 60) && $0.time <= end.addingTimeInterval(30 * 60) }
        if window.isEmpty, let s = snapshot(at: start) { window = [s] }
        guard !window.isEmpty else { return nil }
        let n = Double(window.count)
        func mean(_ k: KeyPath<WeatherSnapshot, Double?>) -> Double? {
            let v = window.compactMap { $0[keyPath: k] }
            return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
        }
        let sx = window.map { $0.windSpeedMps * sin($0.windFromDeg * .pi / 180) }.reduce(0, +)
        let cx = window.map { $0.windSpeedMps * cos($0.windFromDeg * .pi / 180) }.reduce(0, +)
        var dir = atan2(sx, cx) * 180 / .pi
        if dir < 0 { dir += 360 }
        return WeatherSnapshot(
            time: window[0].time,
            temperatureC: window.map(\.temperatureC).reduce(0, +) / n,
            windSpeedMps: window.map(\.windSpeedMps).reduce(0, +) / n,
            windFromDeg: dir,
            surfacePressureHPa: mean(\.surfacePressureHPa),
            relativeHumidity: mean(\.relativeHumidity),
            cloudCoverPercent: mean(\.cloudCoverPercent),
            isDay: window[0].isDay)
    }

    /// Live pressure if the source has it, else ISA at the grid elevation (or `fallbackElevationM`).
    public func pressureHPa(for s: WeatherSnapshot, fallbackElevationM: Double) -> Double {
        s.surfacePressureHPa ?? AirPhysics.standardPressureHPa(elevationM: elevationM ?? fallbackElevationM)
    }
}

/// 0.1° grid cell (~11 km). Cache key; requests go to the cell centre so nearby fixes share a result.
public struct WeatherCell: Codable, Sendable, Hashable, CustomStringConvertible {
    public var lat10: Int
    public var lon10: Int

    public init(latitude: Double, longitude: Double) {
        lat10 = Int((latitude * 10).rounded())
        lon10 = Int((longitude * 10).rounded())
    }

    public var latitude: Double { Double(lat10) / 10 }
    public var longitude: Double { Double(lon10) / 10 }
    public var description: String { String(format: "%.1f,%.1f", latitude, longitude) }
}

// MARK: - Open-Meteo

/// https://open-meteo.com/en/docs — no key, free for non-commercial use, self-hostable.
public enum OpenMeteo {
    static let vars = "temperature_2m,relative_humidity_2m,wind_speed_10m,wind_direction_10m,surface_pressure,cloud_cover,is_day"

    public static func request(cell: WeatherCell, base: URL) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent("v1/forecast"), resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "latitude", value: String(format: "%.1f", cell.latitude)),
            .init(name: "longitude", value: String(format: "%.1f", cell.longitude)),
            .init(name: "hourly", value: vars),
            .init(name: "wind_speed_unit", value: "ms"),
            .init(name: "timeformat", value: "unixtime"),
            .init(name: "past_hours", value: "2"),
            .init(name: "forecast_hours", value: "24"),
        ]
        var r = URLRequest(url: c.url!, timeoutInterval: 10)
        r.cachePolicy = .reloadIgnoringLocalCacheData   // we cache ourselves
        return r
    }

    struct Response: Decodable {
        var elevation: Double?
        var hourly: Hourly

        struct Hourly: Decodable {
            var time: [Double]
            var temperature: [Double?]
            var humidity: [Double?]?
            var windSpeed: [Double?]
            var windDirection: [Double?]
            var pressure: [Double?]?
            var cloudCover: [Double?]?
            var isDay: [Int?]?

            enum CodingKeys: String, CodingKey {
                case time
                case temperature = "temperature_2m"
                case humidity = "relative_humidity_2m"
                case windSpeed = "wind_speed_10m"
                case windDirection = "wind_direction_10m"
                case pressure = "surface_pressure"
                case cloudCover = "cloud_cover"
                case isDay = "is_day"
            }
        }
    }

    public static func parse(_ data: Data, cell: WeatherCell, fetchedAt: Date) throws -> WeatherForecast {
        let r = try JSONDecoder().decode(Response.self, from: data)
        let h = r.hourly
        func at<T>(_ a: [T?]?, _ i: Int) -> T? { a.flatMap { i < $0.count ? $0[i] : nil } }
        var hours: [WeatherSnapshot] = []
        for (i, t) in h.time.enumerated() {
            guard let temp = at(h.temperature, i), let ws = at(h.windSpeed, i) else { continue }
            hours.append(WeatherSnapshot(
                time: Date(timeIntervalSince1970: t), temperatureC: temp, windSpeedMps: ws,
                windFromDeg: at(h.windDirection, i) ?? 0, surfacePressureHPa: at(h.pressure, i),
                relativeHumidity: at(h.humidity, i), cloudCoverPercent: at(h.cloudCover, i),
                isDay: at(h.isDay, i).map { $0 != 0 }))
        }
        guard !hours.isEmpty else { throw WeatherError.empty }
        return WeatherForecast(cell: cell, source: .openMeteo, fetchedAt: fetchedAt, elevationM: r.elevation, hours: hours)
    }
}

/// A point to look up the height of, rounded to 0.001° (~100 m) so an exact address never leaves the phone.
/// The height data is a 90 m grid, so nothing is lost.
public struct HeightPoint: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public init(latitude: Double, longitude: Double) {
        self.latitude = (latitude * 1000).rounded() / 1000
        self.longitude = (longitude * 1000).rounded() / 1000
    }
}

/// https://open-meteo.com/en/docs/elevation-api: Copernicus GLO-90 heights, up to 100 points per call.
extension OpenMeteo {
    struct Heights: Decodable { var elevation: [Double?] }

    static func heightRequest(_ points: [HeightPoint], base: URL) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent("v1/elevation"), resolvingAgainstBaseURL: false)!
        let list = { (v: [Double]) in v.map { String(format: "%.3f", $0) }.joined(separator: ",") }
        c.queryItems = [.init(name: "latitude", value: list(points.map(\.latitude))),
                        .init(name: "longitude", value: list(points.map(\.longitude)))]
        return URLRequest(url: c.url!, timeoutInterval: 10)
    }
}

// MARK: - NWS (US backup, no pressure)

/// https://www.weather.gov/documentation/services-web-API — /points/{lat},{lon} → forecastHourly.
public enum NWS {
    static let base = URL(string: "https://api.weather.gov")!
    /// NWS requires a User-Agent; keep it generic.
    static let userAgent = "ID4Energy-iOS/1.0"

    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 10)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("application/geo+json", forHTTPHeaderField: "Accept")
        return r
    }

    public static func pointsRequest(cell: WeatherCell) -> URLRequest {
        request(URL(string: "\(base.absoluteString)/points/" + String(format: "%.4f,%.4f", cell.latitude, cell.longitude))!)
    }

    struct Points: Decodable {
        struct P: Decodable { var forecastHourly: URL }
        var properties: P
    }

    struct Hourly: Decodable {
        struct P: Decodable {
            var elevation: QV?
            var periods: [Period]
        }
        struct QV: Decodable { var value: Double? }
        struct Period: Decodable {
            var startTime: String
            var temperature: Double
            var temperatureUnit: String?
            var windSpeed: String?
            var windDirection: String?
            var relativeHumidity: QV?
        }
        var properties: P
    }

    public static func parseForecastURL(_ data: Data) throws -> URL {
        try JSONDecoder().decode(Points.self, from: data).properties.forecastHourly
    }

    public static func parseHourly(_ data: Data, cell: WeatherCell, fetchedAt: Date) throws -> WeatherForecast {
        let r = try JSONDecoder().decode(Hourly.self, from: data)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let hours: [WeatherSnapshot] = r.properties.periods.prefix(36).compactMap { p in
            guard let t = iso.date(from: p.startTime) else { return nil }
            let c = (p.temperatureUnit ?? "F") == "C" ? p.temperature : Units.fToC(p.temperature)
            return WeatherSnapshot(
                time: t, temperatureC: c,
                windSpeedMps: windSpeedMps(p.windSpeed ?? "") ?? 0,
                windFromDeg: compassDeg(p.windDirection ?? "") ?? 0,
                surfacePressureHPa: nil, relativeHumidity: p.relativeHumidity?.value)
        }
        guard !hours.isEmpty else { throw WeatherError.empty }
        return WeatherForecast(cell: cell, source: .nws, fetchedAt: fetchedAt,
                               elevationM: r.properties.elevation?.value, hours: hours)
    }

    /// "10 mph", "5 to 10 mph", "15 km/h" → m/s. Ranges use the mean.
    static func windSpeedMps(_ s: String) -> Double? {
        let nums = s.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Double($0) }
        guard !nums.isEmpty else { return nil }
        let v = nums.reduce(0, +) / Double(nums.count)
        return s.contains("km") ? v / 3.6 : v * Units.mpsPerMph
    }

    static let points = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]

    static func compassDeg(_ s: String) -> Double? {
        points.firstIndex(of: s.uppercased()).map { Double($0) * 22.5 }
    }
}

public enum WeatherError: Error, Equatable {
    case empty
    case http(Int)
    case unavailable
}

// MARK: - Service: cache → Open-Meteo → NWS → stale cache

public struct WeatherResult: Sendable, Equatable {
    public var forecast: WeatherForecast
    /// true = network failed and this is an older cached forecast.
    public var isStale: Bool
}

/// Cache by 0.1° cell, refresh after 30 min, serve stale up to 24 h when offline.
public actor WeatherService {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public var refreshAfter: TimeInterval = 30 * 60
    public var maxStale: TimeInterval = 24 * 3600

    private let fetch: Fetch
    private let openMeteoBase: URL
    private let useNWS: Bool
    private let cacheFile: URL?
    private let now: @Sendable () -> Date
    private var cache: [WeatherCell: WeatherForecast] = [:]
    private var loaded = false

    /// - Parameters:
    ///   - openMeteoBase: point at a self-hosted instance on the homelab if you outgrow the free API.
    ///   - cacheFile: JSON on disk so a cold start with no signal still has the last forecast.
    public init(fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) },
                openMeteoBase: URL = URL(string: "https://api.open-meteo.com")!,
                useNWS: Bool = true,
                cacheFile: URL? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetch = fetch
        self.openMeteoBase = openMeteoBase
        self.useNWS = useNWS
        self.cacheFile = cacheFile
        self.now = now
    }

    public func forecast(latitude: Double, longitude: Double) async -> WeatherResult? {
        loadIfNeeded()
        let cell = WeatherCell(latitude: latitude, longitude: longitude)
        let t = now()
        if let c = cache[cell], t.timeIntervalSince(c.fetchedAt) < refreshAfter, c.snapshot(at: t) != nil {
            return WeatherResult(forecast: c, isStale: false)
        }
        var fresh = await fetchOpenMeteo(cell, t)
        if fresh == nil { fresh = try? await fetchNWS(cell, t) }
        if let f = fresh {
            cache[cell] = f
            save()
            return WeatherResult(forecast: f, isStale: false)
        }
        if let c = cache[cell], t.timeIntervalSince(c.fetchedAt) < maxStale, c.snapshot(at: t) != nil {
            return WeatherResult(forecast: c, isStale: true)
        }
        return nil
    }

    /// Height change from start to destination, m; nil if it can't be looked up. Both ends come from the same
    /// map data, so its offset cancels (phone GPS height can be tens of metres off right after a start).
    public func netClimbM(from a: HeightPoint, to b: HeightPoint) async -> Double? {
        guard let data = try? await get(OpenMeteo.heightRequest([a, b], base: openMeteoBase)),
              let h = try? JSONDecoder().decode(OpenMeteo.Heights.self, from: data).elevation,
              h.count == 2, let start = h[0], let end = h[1] else { return nil }
        return end - start
    }

    private func fetchOpenMeteo(_ cell: WeatherCell, _ t: Date) async -> WeatherForecast? {
        guard let data = try? await get(OpenMeteo.request(cell: cell, base: openMeteoBase)) else { return nil }
        return try? OpenMeteo.parse(data, cell: cell, fetchedAt: t)
    }

    private func fetchNWS(_ cell: WeatherCell, _ t: Date) async throws -> WeatherForecast {
        guard useNWS else { throw WeatherError.unavailable }
        let url = try NWS.parseForecastURL(try await get(NWS.pointsRequest(cell: cell)))
        return try NWS.parseHourly(try await get(NWS.request(url)), cell: cell, fetchedAt: t)
    }

    private func get(_ r: URLRequest) async throws -> Data {
        let (data, resp) = try await fetch(r)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw WeatherError.http(h.statusCode) }
        return data
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let cacheFile, let data = try? Data(contentsOf: cacheFile),
              let list = try? JSONDecoder().decode([WeatherForecast].self, from: data) else { return }
        for f in list { cache[f.cell] = f }
    }

    private func save() {
        guard let cacheFile else { return }
        let t = now()
        cache = cache.filter { t.timeIntervalSince($0.value.fetchedAt) < maxStale }
        if let data = try? JSONEncoder().encode(Array(cache.values)) {
            try? data.write(to: cacheFile, options: .atomic)
        }
    }
}

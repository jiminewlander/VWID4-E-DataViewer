import Foundation

/// Raw adapter traffic log, one plain-text file per connection. Meant to be shared after a car test:
/// every command, every reply (with `\r` made visible), stale/unsolicited frames, timeouts and decode results.
///
///     2026-12-12T22:10:01.123Z +12.345 TX 221E3B
///     2026-12-12T22:10:01.161Z +12.383 RX 621E3B05F4
///     2026-12-12T22:10:01.161Z +12.383 OK bms-1E3B packVoltage=381.0
///
/// Thread-safe; writes are buffered on a private queue and flushed every 50 lines or on `close()`.
public final class SessionLog: @unchecked Sendable {
    public enum Kind: String, Sendable {
        case tx = "TX"           // command sent
        case rx = "RX"           // reply paired with the command
        case stale = "STALE"     // reply that did not match the pending command (discarded)
        case unsolicited = "UNSOL" // text with no request pending
        case timeout = "TIMEOUT"
        case ok = "OK"           // decoded value
        case err = "ERR"         // per-DID error
        case info = "INFO"
        case gps = "GPS"         // phone location fix (lat/lon/alt/speed)
        case pred = "PRED"       // what the app predicted (see PredictionRecorder)
    }

    public struct File: Identifiable, Hashable, Sendable {
        public var id: URL { url }
        public let url: URL
        public let created: Date
        public let bytes: Int
        public init(url: URL, created: Date, bytes: Int) { self.url = url; self.created = created; self.bytes = bytes }
    }

    public let url: URL
    private let queue = DispatchQueue(label: "sessionlog")
    private let start = Date()
    private var handle: FileHandle?
    private var buffer: [String] = []
    private var bytesWritten = 0
    /// Stop writing past this size; a long drive at ~20 req/s is ~5 MB/h.
    private let maxBytes = 25_000_000
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init(directory: URL, header: String = "") {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        url = directory.appendingPathComponent("obd-session-\(f.string(from: start)).log")
        FileManager.default.createFile(atPath: url.path, contents: Data("# \(header)\n".utf8))
        handle = try? FileHandle(forWritingTo: url)
        Self.prune(directory, sparing: url)
    }

    public static func visible(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
    }

    public func record(_ kind: Kind, _ text: String) {
        let now = Date()
        queue.async {
            let line = "\(self.iso.string(from: now)) +\(String(format: "%.3f", now.timeIntervalSince(self.start))) \(kind.rawValue) \(Self.visible(text))"
            self.buffer.append(line)
            if self.buffer.count >= 50 { self.flushLocked() }
        }
    }

    public func flush() { queue.sync { flushLocked() } }

    public func close() {
        queue.sync {
            flushLocked()
            try? handle?.close()
            handle = nil
        }
    }

    private func flushLocked() {
        guard let handle, !buffer.isEmpty, bytesWritten < maxBytes else { buffer.removeAll(); return }
        var text = buffer.joined(separator: "\n") + "\n"
        buffer.removeAll(keepingCapacity: true)
        if bytesWritten + text.utf8.count >= maxBytes { text += "# log size cap reached, further lines dropped\n" }
        let data = Data(text.utf8)
        bytesWritten += data.count
        do { try handle.seekToEnd(); try handle.write(contentsOf: data) } catch { /* disk full: drop */ }
    }

    public static func list(in directory: URL) -> [File] {
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return urls.filter { $0.pathExtension == "log" }.compactMap { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return File(url: u, created: v?.creationDate ?? .distantPast, bytes: v?.fileSize ?? 0)
        }.sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
    }

    /// Retention. Logs under `idleBytes` are car-off reconnects (connect, ATRV, "car asleep", BLE drop:
    /// ~1.6 KB each). The CX re-pairs every time it wakes in the garage, so these pile up fast, and with a
    /// plain keep-newest-20 they pushed real drive logs out within an evening (2026-12-17 drive home lost).
    /// So the two kinds get separate budgets: idle logs can never evict a drive.
    public static let idleBytes = 8_000
    public static let keepIdle = 5
    public static let keepData = 40

    /// Files to delete, given the directory listing (newest first) and the file being created now.
    public static func pruneVictims(_ files: [File], sparing current: URL? = nil) -> [File] {
        let old = files.filter { $0.url.standardizedFileURL != current?.standardizedFileURL }
        let idle = old.filter { $0.bytes < idleBytes }
        let data = old.filter { $0.bytes >= idleBytes }
        return Array(idle.dropFirst(keepIdle)) + Array(data.dropFirst(keepData))
    }

    private static func prune(_ directory: URL, sparing current: URL) {
        for f in pruneVictims(list(in: directory), sparing: current) { try? FileManager.default.removeItem(at: f.url) }
    }
}

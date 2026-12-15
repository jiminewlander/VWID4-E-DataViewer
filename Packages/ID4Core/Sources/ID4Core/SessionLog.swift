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
    }

    public struct File: Identifiable, Hashable, Sendable {
        public var id: URL { url }
        public let url: URL
        public let created: Date
        public let bytes: Int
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
        Self.prune(directory, keep: 20)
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

    private static func prune(_ directory: URL, keep: Int) {
        for f in list(in: directory).dropFirst(keep) { try? FileManager.default.removeItem(at: f.url) }
    }
}

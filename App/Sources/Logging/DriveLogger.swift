import Foundation
import ID4Core

/// Append-only CSV per drive in Documents/drives. Plain files beat SwiftData here:
/// trivially exportable, greppable, and readable by pandas/Excel. Revisit if we need queries.
actor DriveLogger {
    struct DriveFile: Identifiable, Hashable, Sendable {
        var id: URL { url }
        let url: URL
        let created: Date
        let bytes: Int
    }

    private let dir: URL
    private var handle: FileHandle?
    private var currentURL: URL?
    private var buffer: [String] = []
    private var lastWrite: Date = .distantPast
    /// Rows are written at most this often; values in between are merged into the snapshot.
    var minInterval: TimeInterval = 1

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        dir = docs.appendingPathComponent("drives", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    var currentFile: URL? { currentURL }

    func log(_ sample: TelemetrySample) {
        guard sample.timestamp.timeIntervalSince(lastWrite) >= minInterval else { return }
        lastWrite = sample.timestamp
        if handle == nil { openNew() }
        buffer.append(DriveCSV.row(sample))
        if buffer.count >= 10 { flush() }
    }

    func endDrive() {
        flush()
        try? handle?.close()
        handle = nil
        currentURL = nil
    }

    func flush() {
        guard let handle, !buffer.isEmpty else { return }
        let data = Data((buffer.joined(separator: "\n") + "\n").utf8)
        buffer.removeAll(keepingCapacity: true)
        do { try handle.seekToEnd(); try handle.write(contentsOf: data) } catch { /* disk full etc.: drop rows */ }
    }

    func drives() -> [DriveFile] {
        flush()
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        return urls.filter { $0.pathExtension == "csv" }.compactMap { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return DriveFile(url: u, created: v?.creationDate ?? .distantPast, bytes: v?.fileSize ?? 0)
        }.sorted { $0.created > $1.created }
    }

    private func openNew() {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("drive-\(f.string(from: Date())).csv")
        FileManager.default.createFile(atPath: url.path, contents: Data((DriveCSV.header + "\n").utf8),
                                       attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        handle = try? FileHandle(forWritingTo: url)
        currentURL = url
    }
}

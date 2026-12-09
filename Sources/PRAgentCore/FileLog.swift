import Foundation

public final class FileLog: Sendable {
    private let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }

    public func info(_ m: String) { write("INFO", m) }
    public func error(_ m: String) { write("ERROR", m) }

    private func write(_ level: String, _ message: String) {
        let stamp = Date().formatted(.iso8601)
        let data = Data("\(stamp) \(level) \(message)\n".utf8)
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

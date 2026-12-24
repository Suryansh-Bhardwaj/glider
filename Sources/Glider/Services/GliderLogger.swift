import Foundation

/// Lightweight, thread-safe local diagnostic logger writing strictly inside
/// `~/Desktop/Glider/Logs/glider.log` with automatic 512 KB size rotation.
public final class GliderLogger: @unchecked Sendable {
    public static let shared = GliderLogger()

    private let lock = NSLock()
    private let maxBytes: UInt64 = 512 * 1024
    private let logFileURL: URL
    private let formatter: ISO8601DateFormatter

    private init() {
        let projectDir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Desktop/Glider/Logs", isDirectory: true)
        self.logFileURL = projectDir.appendingPathComponent("glider.log")
        self.formatter = ISO8601DateFormatter()
        self.formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    public var logPath: String {
        logFileURL.path
    }

    public func info(_ category: String, _ message: String) {
        write(level: "INFO", category: category, message: message)
    }

    public func error(_ category: String, _ message: String) {
        write(level: "ERROR", category: category, message: message)
    }

    private func write(level: String, category: String, message: String) {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Rotate if log grows past 512 KB
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64,
           size > maxBytes {
            let backup = dir.appendingPathComponent("glider.log.1")
            try? fm.removeItem(at: backup)
            try? fm.moveItem(at: logFileURL, to: backup)
        }

        let timestamp = formatter.string(from: Date())
        let line = "[\(timestamp)] [\(level)] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if fm.fileExists(atPath: logFileURL.path),
           let handle = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logFileURL, options: .atomic)
        }
    }
}

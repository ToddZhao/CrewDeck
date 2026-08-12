import Foundation
import os.log

/// Lightweight diagnostics logger for the subscription/activation flow.
///
/// Writes to both `os.log` (subsystem `app.crewdeck.subscription`) and a local
/// file at `~/Library/Logs/CrewDeck/subscription.log`. The file append runs on a
/// serial background queue so it never blocks the main actor. If the sandbox
/// prevents creating the log directory, logging silently degrades to os.log only
/// — it must never throw and interrupt activation.
final class SubLogger {
    static let shared = SubLogger()

    private let osLog: OSLog
    private let fileQueue = DispatchQueue(label: "app.crewdeck.subscription.log")
    private let fileManager = FileManager.default
    private var logFileURL: URL?

    private init() {
        osLog = OSLog(subsystem: "app.crewdeck.subscription", category: "subscription")
        if let base = try? fileManager.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let dir = base.appendingPathComponent("Logs/CrewDeck", isDirectory: true)
            do {
                try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
                logFileURL = dir.appendingPathComponent("subscription.log")
            } catch {
                // Degrade to os.log only.
                logFileURL = nil
            }
        }
    }

    /// Path to the log file (for "reveal in Finder" / export). Nil if file logging unavailable.
    var fileURL: URL? { logFileURL }

    func debug(_ message: String) { emit(message, level: "DEBUG", type: .debug) }
    func info(_ message: String)  { emit(message, level: "INFO",  type: .info) }
    func error(_ message: String) { emit(message, level: "ERROR", type: .error) }

    private func emit(_ message: String, level: String, type: OSLogType) {
        let stamp = Self.timestamp()
        let line = "[\(stamp)][\(level)] \(message)"
        os_log("%{public}@", log: osLog, type: type, line)

        guard let url = logFileURL else { return }
        fileQueue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                if let data = (line + "\n").data(using: .utf8) {
                    handle.write(data)
                }
            } else if let data = (line + "\n").data(using: .utf8) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
}

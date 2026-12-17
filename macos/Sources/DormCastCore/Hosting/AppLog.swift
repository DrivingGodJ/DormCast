import Foundation
import os

public enum AppLog {
    public enum Level: String, Sendable {
        case debug = "DEBUG"
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    private static let lock = NSLock()
    private static let logger = Logger(subsystem: "com.dormcast.app", category: "DormCast")
    private static let maxLogFileBytes: UInt64 = 5 * 1024 * 1024
    private static let maxBackupCount = 4
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public static var echoToStdout: Bool = false

    public static var directoryURL: URL {
        let logsBase = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return logsBase
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("DormCast", isDirectory: true)
    }

    public static var logFileURL: URL {
        directoryURL.appendingPathComponent("dormcast.log", isDirectory: false)
    }

    public static func write(
        _ message: String,
        error: Error? = nil,
        level: Level = .info,
        category: String = "DormCast"
    ) {
        let timestamp = isoFormatter.string(from: Date())
        let errorSuffix: String
        if let error {
            errorSuffix = " \(String(describing: type(of: error))): \(error.localizedDescription)"
        } else {
            errorSuffix = ""
        }
        let line = "\(timestamp) [\(level.rawValue)] [\(category)] \(message)\(errorSuffix)"

        switch level {
        case .debug:
            logger.debug("\(line, privacy: .public)")
        case .info:
            logger.info("\(line, privacy: .public)")
        case .warning:
            logger.warning("\(line, privacy: .public)")
        case .error:
            logger.error("\(line, privacy: .public)")
        }

        if echoToStdout {
            print(line)
        }

        appendLineToFile(line + "\n")
    }

    public static func readRecentLines(maxBytes: Int = 64 * 1024) -> String {
        lock.lock()
        defer { lock.unlock() }

        let url = logFileURL
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ""
        }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        let offset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func appendLineToFile(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }

        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)

            let activeURL = logFileURL
            rotateIfNeeded(at: activeURL, incomingBytes: UInt64(data.count), fileManager: fm)

            if !fm.fileExists(atPath: activeURL.path) {
                fm.createFile(atPath: activeURL.path, contents: data)
                return
            }

            let handle = try FileHandle(forWritingTo: activeURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Logging must never interrupt audio pipelines or shutdown.
        }
    }

    private static func rotateIfNeeded(at activeURL: URL, incomingBytes: UInt64, fileManager fm: FileManager) {
        guard let attrs = try? fm.attributesOfItem(atPath: activeURL.path),
              let currentSize = attrs[.size] as? UInt64,
              currentSize + incomingBytes > maxLogFileBytes else {
            return
        }

        for index in stride(from: maxBackupCount, through: 1, by: -1) {
            let src = index == 1
                ? activeURL
                : directoryURL.appendingPathComponent("dormcast.log.\(index - 1)")
            let dst = directoryURL.appendingPathComponent("dormcast.log.\(index)")
            guard fm.fileExists(atPath: src.path) else { continue }
            try? fm.removeItem(at: dst)
            try? fm.moveItem(at: src, to: dst)
        }
    }
}

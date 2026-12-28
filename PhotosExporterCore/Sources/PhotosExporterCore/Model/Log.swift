import Foundation
import os

/// Logs to the unified log and mirrors to stdout, so headless runs from Xcode or a terminal show progress.
public struct Log: Sendable {
    private let logger: os.Logger
    private let category: String

    public init(_ category: String) {
        self.category = category
        self.logger = os.Logger(subsystem: "de.bentele.PhotosExporter", category: category)
    }

    public func debug(_ message: @autoclosure () -> String) {
        #if DEBUG
        let text = message()
        logger.debug("\(text, privacy: .public)")
        #endif
    }

    public func info(_ message: @autoclosure () -> String) {
        let text = message()
        logger.info("\(text, privacy: .public)")
        mirror("info", text)
    }

    public func warn(_ message: @autoclosure () -> String) {
        let text = message()
        logger.warning("\(text, privacy: .public)")
        mirror("warn", text)
    }

    public func error(_ message: @autoclosure () -> String) {
        let text = message()
        logger.error("\(text, privacy: .public)")
        mirror("error", text)
    }

    private func mirror(_ level: String, _ text: String) {
        let line = "\(Date().formatted(.iso8601)) \(category) \(level): \(text)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

/// Measures wall-clock time per named stage and reports a summary.
public final class StageTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(name: String, seconds: Double)] = []
    private let log = Log("Timing")

    public init() {}

    @discardableResult
    public func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let start = ContinuousClock.now
        defer { record(name, since: start) }
        return try body()
    }

    @discardableResult
    public func measure<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let start = ContinuousClock.now
        defer { record(name, since: start) }
        return try await body()
    }

    public var summary: [(name: String, seconds: Double)] {
        lock.withLock { entries }
    }

    public func logSummary() {
        for entry in summary {
            log.info(String(format: "%-28@ %8.2fs", entry.name as NSString, entry.seconds))
        }
    }

    private func record(_ name: String, since start: ContinuousClock.Instant) {
        let duration = ContinuousClock.now - start
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        lock.withLock { entries.append((name, seconds)) }
        log.info(String(format: "%@ took %.2fs", name, seconds))
    }
}

import Foundation

public struct FileOperationError: Error, CustomStringConvertible {
    public var operation: String
    public var path: String
    public var detail: String

    init(_ operation: String, _ path: String, errno code: Int32) {
        self.operation = operation
        self.path = path
        self.detail = String(cString: strerror(code))
    }

    init(_ operation: String, _ path: String, detail: String) {
        self.operation = operation
        self.path = path
        self.detail = detail
    }

    public var description: String { "\(operation) failed for \(path): \(detail)" }
}

/// Thin wrappers over the system calls the executor uses; every failure names the file.
enum FileOps {
    static func mkdir(_ path: String) throws {
        guard Darwin.mkdir(path, 0o755) == 0 else { throw FileOperationError("mkdir", path, errno: errno) }
    }

    static func link(_ source: String, _ destination: String) throws {
        guard Darwin.link(source, destination) == 0 else {
            throw FileOperationError("link", "\(source) -> \(destination)", errno: errno)
        }
    }

    /// Data, extended attributes and permissions, like `FileManager.copyItem`; fails if `destination` exists.
    static func copy(_ source: String, _ destination: String) throws {
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)
        guard copyfile(source, destination, nil, flags) == 0 else {
            throw FileOperationError("copy", "\(source) -> \(destination)", errno: errno)
        }
    }

    static func size(_ path: String) -> UInt64? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return UInt64(info.st_size)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Deletes a file, symlink or directory tree; a directory gets 3 attempts (Spotlight/Finder may hold files briefly).
    static func removeIfExists(_ path: String, log: Log) throws {
        guard exists(path) else { return }
        log.info("Delete \(path)")
        var lastError: Error?
        for attempt in 1...3 {
            do {
                try FileManager.default.removeItem(atPath: path)
                return
            } catch {
                lastError = error
                log.warn("Unable to delete \(path) (attempt \(attempt)/3): \(error)")
                if attempt < 3 { Thread.sleep(forTimeInterval: 1) }
            }
        }
        throw FileOperationError("delete", path, detail: "\(lastError!)")
    }
}

/// Runs blocking work on at most `limit` threads; stops claiming new items after the first failure and rethrows it.
enum Parallel {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0
        private let count: Int
        private(set) var firstError: Error?
        private(set) var done = 0

        init(count: Int) { self.count = count }

        func claim() -> Int? {
            lock.withLock {
                guard firstError == nil, next < count else { return nil }
                defer { next += 1 }
                return next
            }
        }

        /// Returns the number of finished items.
        func finish() -> Int {
            lock.withLock { done += 1; return done }
        }

        func fail(_ error: Error) {
            lock.withLock { if firstError == nil { firstError = error } }
        }
    }

    static func forEach<T: Sendable>(
        _ items: [T], limit: Int, progress: (@Sendable (Int) -> Void)? = nil, _ body: @Sendable (T) throws -> Void
    ) throws {
        guard !items.isEmpty else { return }
        let state = State(count: items.count)
        DispatchQueue.concurrentPerform(iterations: max(1, min(limit, items.count))) { _ in
            while let index = state.claim() {
                do {
                    try body(items[index])
                } catch {
                    state.fail(error)
                    return
                }
                let done = state.finish()
                progress?(done)
            }
        }
        if let error = state.firstError { throw error }
    }
}

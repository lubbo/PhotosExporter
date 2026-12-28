import Foundation

/// What differs between backup styles: where unchanged files may be linked from, and how a finished run is published.
public protocol ExportMode: Sendable {
    var name: String { get }
    /// Previous exports to hard-link unchanged files from, in priority order. Only existing ones are used.
    func previousExportRoots(layout: ExportLayout, baseExportPath: String?) -> [String]
    /// Link new files straight from the Photos library when it is on the target volume.
    var linksFromLibrary: Bool { get }
    /// Turns the completed `InProgress` folder into the published backup.
    func finish(layout: ExportLayout, versions: [PhotoVersion]) throws
}

/// Time Machine style: one dated folder per run, unchanged files hard-linked to `Latest`.
public struct IncrementalMode: ExportMode {
    private let log = Log("Incremental")
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public var name: String { "incremental" }
    public var linksFromLibrary: Bool { false }

    public func previousExportRoots(layout: ExportLayout, baseExportPath: String?) -> [String] {
        [baseExportPath, layout.latestPath].compactMap { $0 }
    }

    /// Invariant: no `InProgress` folder, dated folders and a `Latest` symlink mean the last run succeeded.
    public func finish(layout: ExportLayout, versions: [PhotoVersion]) throws {
        try FileOps.removeIfExists(layout.latestPath, log: log)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let backupPath = "\(layout.targetPath)/\(formatter.string(from: now()))"
        do {
            try FileManager.default.moveItem(atPath: layout.inProgressPath, toPath: backupPath)
            try FileManager.default.createSymbolicLink(atPath: layout.latestPath, withDestinationPath: backupPath)
        } catch {
            throw FileOperationError("publish backup", backupPath, detail: "\(error)")
        }
        log.info("Backup published at \(backupPath)")
    }
}

/// One `Snapshot` folder, replaced on every run; on the library's volume, files are hard links into the library.
public struct SnapshotMode: ExportMode {
    private let log = Log("Snapshot")
    public var deleteFlatPath: Bool

    public init(deleteFlatPath: Bool = true) {
        self.deleteFlatPath = deleteFlatPath
    }

    public var name: String { "snapshot" }
    public var linksFromLibrary: Bool { true }

    public func previousExportRoots(layout: ExportLayout, baseExportPath: String?) -> [String] {
        [baseExportPath].compactMap { $0 }
    }

    public func finish(layout: ExportLayout, versions: [PhotoVersion]) throws {
        if deleteFlatPath {
            for version in PhotoVersion.allCases {
                try FileOps.removeIfExists(ExportLayout.flatPath(layout.inProgressPath, version), log: log)
                try FileOps.removeIfExists(ExportLayout.convertedPath(layout.inProgressPath, version), log: log)
            }
        }
        try FileOps.removeIfExists(layout.snapshotPath, log: log)
        do {
            try FileManager.default.moveItem(atPath: layout.inProgressPath, toPath: layout.snapshotPath)
        } catch {
            throw FileOperationError("publish snapshot", layout.snapshotPath, detail: "\(error)")
        }
        log.info("Snapshot published at \(layout.snapshotPath)")
    }
}

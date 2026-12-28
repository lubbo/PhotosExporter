import Foundation

/// Paths of one export target. The layout must stay compatible with existing backups.
public struct ExportLayout: Sendable {
    public static let flatFolderName = ".flat"
    public static let convertedFolderName = ".converted"
    /// Folders with more assets than this per subfolder get split into `.flat/<n>/`.
    public static let assetsPerSubFolder = 6000

    public let targetPath: String

    public init(targetPath: String) {
        self.targetPath = targetPath
    }

    public var inProgressPath: String { "\(targetPath)/InProgress" }
    public var latestPath: String { "\(targetPath)/Latest" }
    public var snapshotPath: String { "\(targetPath)/Snapshot" }

    public static func versionPath(_ exportRoot: String, _ version: PhotoVersion) -> String {
        "\(exportRoot)/\(version.folderName)"
    }

    public static func flatPath(_ exportRoot: String, _ version: PhotoVersion) -> String {
        "\(versionPath(exportRoot, version))/\(flatFolderName)"
    }

    public static func convertedPath(_ exportRoot: String, _ version: PhotoVersion) -> String {
        "\(versionPath(exportRoot, version))/\(convertedFolderName)"
    }
}

/// A `.flat`-style folder: files named `<asset id>.<ext>`, optionally sharded into `<djb2(id) % n>/`.
public struct ShardedFolder: Sendable, Equatable {
    public var path: String
    public var countSubFolders: Int

    public init(path: String, countSubFolders: Int) {
        self.path = path
        self.countSubFolders = countSubFolders
    }

    public func relativePath(id: String, pathExtension: String) -> String {
        if countSubFolders > 0 {
            return "\(Self.shard(of: id, count: countSubFolders))/\(id).\(pathExtension)"
        }
        return "\(id).\(pathExtension)"
    }

    public func filePath(id: String, pathExtension: String) -> String {
        "\(path)/\(relativePath(id: id, pathExtension: pathExtension))"
    }

    static func shard(of id: String, count: Int) -> Int {
        Int(djb2(id).magnitude % UInt(count))
    }

    /// hash(0) = 5381; hash(i) = hash(i-1) * 33 + scalar(i), with overflow wrap-around.
    static func djb2(_ string: String) -> Int {
        string.unicodeScalars.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1.value) }
    }
}

/// The files present in a sharded folder of an existing export, with their sizes.
public struct FolderIndex: Sendable {
    public var folder: ShardedFolder
    /// Key: `FileNameKey`-normalized path relative to `folder.path`.
    public var sizes: [String: UInt64]

    public init(folder: ShardedFolder, sizes: [String: UInt64] = [:]) {
        self.folder = folder
        self.sizes = sizes
    }
}

/// How file names compare on the target volume (HFS+/APFS are normalization-insensitive, usually case-insensitive).
public struct FileNameKey: Sendable {
    public var caseSensitive: Bool

    public init(caseSensitive: Bool) {
        self.caseSensitive = caseSensitive
    }

    public func callAsFunction(_ name: String) -> String {
        let decomposed = name.decomposedStringWithCanonicalMapping
        return caseSensitive ? decomposed : decomposed.lowercased()
    }
}

public struct FileLink: Sendable, Equatable {
    public var source: String
    public var destination: String
}

public struct FileCopy: Sendable, Equatable {
    public var source: String
    public var destination: String
    public var size: UInt64
}

public struct HeicConversion: Sendable, Equatable {
    public var source: String
    public var destination: String
}

public struct TagAssignment: Sendable, Equatable {
    public var path: String
    public var tags: [String]
}

public struct DateAssignment: Sendable, Equatable {
    public var path: String
    public var modificationDate: Date
}

/// Everything an export writes, grouped by execution phase.
public struct ExportPlan: Sendable {
    /// Phase 1, in creation order.
    public var directories: [String] = []
    /// Phase 2: copies into `.flat`.
    public var copies: [FileCopy] = []
    /// Phase 3a: `.flat` files linked from previous exports, the in-progress Originals, or the Photos library.
    public var flatLinks: [FileLink] = []
    /// Phase 3b: HEIC → JPEG into `.converted`.
    public var conversions: [HeicConversion] = []
    /// Phase 3c: `.converted` files reused via hard link.
    public var convertedLinks: [FileLink] = []
    /// Phase 3d: album files linked to `.flat` / `.converted`.
    public var albumLinks: [FileLink] = []
    /// Phase 4.
    public var tags: [TagAssignment] = []
    public var dates: [DateAssignment] = []

    public var bytesToCopy: UInt64 {
        copies.reduce(0) { $0 + $1.size }
    }

    public init() {}
}

import Foundation

public enum PlanningError: Error, CustomStringConvertible {
    case noAssets
    case sourceMissing(asset: String, path: String)

    public var description: String {
        switch self {
        case .noAssets: return "The library contains no assets"
        case .sourceMissing(let asset, let path): return "Source file of asset \(asset) not found: \(path)"
        }
    }
}

/// File metadata the planner needs; injected so planning stays testable without a disk.
public protocol FileProbe: Sendable {
    /// Size in bytes, or nil if the file doesn't exist.
    func size(atPath path: String) -> UInt64?
}

/// An earlier export whose `.flat` / `.converted` files may be hard-linked instead of copied.
public struct PreviousExport: Sendable {
    public var root: String
    public var flat: [PhotoVersion: FolderIndex]
    public var converted: [PhotoVersion: FolderIndex]

    public init(root: String, flat: [PhotoVersion: FolderIndex] = [:], converted: [PhotoVersion: FolderIndex] = [:]) {
        self.root = root
        self.flat = flat
        self.converted = converted
    }
}

public struct PlanOptions: Sendable {
    /// Root of the export being written (normally `<target>/InProgress`).
    public var exportRoot: String
    /// Directories that already exist (target folder); never planned for creation.
    public var existingDirectories: [String]
    /// Versions in export order.
    public var versions: [PhotoVersion]
    public var convertHeicToJpeg: Bool
    /// Candidates to hard-link unchanged files from, in priority order.
    public var previousExports: [PreviousExport]
    /// Hard-link `.flat` files from the Photos library instead of copying (snapshot on the same volume).
    public var linkFromLibrary: Bool
    public var fileNameKey: FileNameKey
    public var include: @Sendable (Asset) -> Bool

    public init(
        exportRoot: String,
        existingDirectories: [String],
        versions: [PhotoVersion],
        convertHeicToJpeg: Bool,
        previousExports: [PreviousExport],
        linkFromLibrary: Bool,
        fileNameKey: FileNameKey,
        include: @escaping @Sendable (Asset) -> Bool
    ) {
        self.exportRoot = exportRoot
        self.existingDirectories = existingDirectories
        self.versions = versions
        self.convertHeicToJpeg = convertHeicToJpeg
        self.previousExports = previousExports
        self.linkFromLibrary = linkFromLibrary
        self.fileNameKey = fileNameKey
        self.include = include
    }
}

/// Builds the complete list of file operations for one export, without touching the target disk.
public struct ExportPlanner {
    private let log = Log("Planner")
    private let options: PlanOptions
    private let probe: FileProbe
    private let naming = FileNaming()

    public init(options: PlanOptions, probe: FileProbe) {
        self.options = options
        self.probe = probe
    }

    /// Where a planned `.flat` / `.converted` file's content comes from.
    private enum Origin {
        /// Hard link to a file that exists before phase 3 starts (previous export, Photos library, or a phase-2 copy).
        case existing(path: String, size: UInt64?)
        /// Content is produced by a conversion in phase 3b.
        case converted(path: String)

        var path: String {
            switch self {
            case .existing(let path, _), .converted(let path): return path
            }
        }
    }

    private struct FlatEntry {
        var origin: Origin
        /// Index of the previous export it was linked from, if unchanged.
        var previousExport: Int?
    }

    private struct VersionState {
        var flat: [String: FlatEntry] = [:]
        var converted: [String: Origin] = [:]
    }

    public func plan(_ library: Library) throws -> ExportPlan {
        guard !library.assets.isEmpty else { throw PlanningError.noAssets }

        var plan = ExportPlan()
        var names = NameAllocator(key: options.fileNameKey)
        options.existingDirectories.forEach { names.registerExisting($0) }

        let countSubFolders = library.assets.count / ExportLayout.assetsPerSubFolder
        let included = library.assets.filter(options.include)
        let assetsByID = Dictionary(library.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let key = options.fileNameKey

        _ = names.directory(options.exportRoot) { plan.directories.append($0) }

        var states: [PhotoVersion: VersionState] = [:]
        for version in options.versions {
            var state = VersionState()
            let flat = ShardedFolder(path: ExportLayout.flatPath(options.exportRoot, version), countSubFolders: countSubFolders)
            let converted = ShardedFolder(path: ExportLayout.convertedPath(options.exportRoot, version), countSubFolders: countSubFolders)
            let originals = version == .originals ? nil : states[.originals]

            // .flat
            if !included.isEmpty {
                createShardedFolder(flat, names: &names, plan: &plan)
            }
            for asset in included {
                for source in [asset.sourceURL(for: version), asset.liveSourceURL(for: version)].compactMap({ $0 }) {
                    try addFlatFile(asset: asset, source: source, version: version, flat: flat,
                                    originals: originals, state: &state, plan: &plan)
                }
                if asset.sourceURL(for: version) == nil {
                    log.warn("Asset \(asset.id) has no \(version.rawValue) file, skipped")
                }
            }

            // .converted
            if options.convertHeicToJpeg {
                var createdConverted = false
                for asset in included {
                    guard let source = asset.sourceURL(for: version), Self.isHeic(source) else { continue }
                    let relative = converted.relativePath(id: asset.id, pathExtension: "jpg")
                    guard state.converted[key(relative)] == nil else { continue }
                    if !createdConverted {
                        createShardedFolder(converted, names: &names, plan: &plan)
                        createdConverted = true
                    }
                    let destination = converted.filePath(id: asset.id, pathExtension: "jpg")
                    let flatRelative = flat.relativePath(id: asset.id, pathExtension: source.pathExtension)
                    let reuse = reusableConversion(asset: asset, version: version, flatEntry: state.flat[key(flatRelative)],
                                                   originals: originals, shards: flat)
                    if let reuse {
                        plan.convertedLinks.append(FileLink(source: reuse.path, destination: destination))
                        state.converted[key(relative)] = reuse
                    } else {
                        plan.conversions.append(HeicConversion(source: source.path, destination: destination))
                        state.converted[key(relative)] = .converted(path: destination)
                    }
                }
            }

            // albums
            let albumRoot = "\(ExportLayout.versionPath(options.exportRoot, version))/\(FileNaming.escape(library.root.name))"
            addAlbum(library.root, path: albumRoot, version: version, flat: flat, converted: converted,
                     assetsByID: assetsByID, names: &names, plan: &plan)

            states[version] = state
        }

        plan.copies.sort { $0.destination < $1.destination }
        return plan
    }

    private func createShardedFolder(_ folder: ShardedFolder, names: inout NameAllocator, plan: inout ExportPlan) {
        _ = names.directory(folder.path) { plan.directories.append($0) }
        for i in 0..<folder.countSubFolders {
            _ = names.directory("\(folder.path)/\(i)") { plan.directories.append($0) }
        }
    }

    private func addFlatFile(
        asset: Asset, source: URL, version: PhotoVersion, flat: ShardedFolder,
        originals: VersionState?, state: inout VersionState, plan: inout ExportPlan
    ) throws {
        let key = options.fileNameKey
        let relative = flat.relativePath(id: asset.id, pathExtension: source.pathExtension)
        guard state.flat[key(relative)] == nil else {
            log.warn("Asset \(asset.id): \(relative) already planned, skipped \(source.path)")
            return
        }
        let destination = flat.filePath(id: asset.id, pathExtension: source.pathExtension)

        var sourceSize: UInt64?
        func requireSourceSize() throws -> UInt64 {
            if let sourceSize { return sourceSize }
            guard let size = probe.size(atPath: source.path) else {
                throw PlanningError.sourceMissing(asset: asset.id, path: source.path)
            }
            sourceSize = size
            return size
        }

        // 1. unchanged file in a previous export or the in-progress Originals (same name and size)
        for (index, previous) in options.previousExports.enumerated() {
            guard let folderIndex = previous.flat[version] else { continue }
            let candidateRelative = folderIndex.folder.relativePath(id: asset.id, pathExtension: source.pathExtension)
            guard let candidateSize = folderIndex.sizes[key(candidateRelative)] else { continue }
            if candidateSize == (try requireSourceSize()) {
                let path = folderIndex.folder.filePath(id: asset.id, pathExtension: source.pathExtension)
                plan.flatLinks.append(FileLink(source: path, destination: destination))
                state.flat[key(relative)] = FlatEntry(origin: .existing(path: path, size: candidateSize), previousExport: index)
                plan.tags.append(TagAssignment(path: destination, tags: asset.keywords))
                return
            }
            log.info("Asset \(asset.id): size differs from \(previous.root), not linked")
        }
        if let originals, let entry = originals.flat[key(relative)] {
            let originalSize: UInt64?
            if case .existing(let path, let size) = entry.origin {
                originalSize = size ?? probe.size(atPath: path)
            } else {
                originalSize = nil
            }
            if let originalSize, originalSize == (try requireSourceSize()) {
                plan.flatLinks.append(FileLink(source: entry.origin.path, destination: destination))
                state.flat[key(relative)] = FlatEntry(origin: entry.origin, previousExport: entry.previousExport)
                plan.tags.append(TagAssignment(path: destination, tags: asset.keywords))
                return
            }
        }

        // 2. new or changed: link straight from the Photos library (never touching its dates), or copy
        if options.linkFromLibrary {
            plan.flatLinks.append(FileLink(source: source.path, destination: destination))
            state.flat[key(relative)] = FlatEntry(origin: .existing(path: source.path, size: sourceSize), previousExport: nil)
        } else {
            let size = try requireSourceSize()
            plan.copies.append(FileCopy(source: source.path, destination: destination, size: size))
            state.flat[key(relative)] = FlatEntry(origin: .existing(path: destination, size: size), previousExport: nil)
            if let date = asset.creationDate {
                plan.dates.append(DateAssignment(path: destination, modificationDate: date))
            }
        }
        plan.tags.append(TagAssignment(path: destination, tags: asset.keywords))
    }

    /// A JPEG converted from identical HEIC content earlier: in the previous export the `.flat` file was linked from,
    /// or in the in-progress Originals.
    private func reusableConversion(
        asset: Asset, version: PhotoVersion, flatEntry: FlatEntry?, originals: VersionState?, shards: ShardedFolder
    ) -> Origin? {
        guard let flatEntry else { return nil }
        let key = options.fileNameKey
        if let index = flatEntry.previousExport, let convertedIndex = options.previousExports[index].converted[version] {
            let relative = convertedIndex.folder.relativePath(id: asset.id, pathExtension: "jpg")
            if let size = convertedIndex.sizes[key(relative)] {
                return .existing(path: convertedIndex.folder.filePath(id: asset.id, pathExtension: "jpg"), size: size)
            }
        }
        if let originals {
            // all versions of one export share the shard count, so relative paths are interchangeable
            let relative = shards.relativePath(id: asset.id, pathExtension: "jpg")
            if let original = originals.converted[key(relative)],
               let source = asset.sourceURL(for: version),
               let originalFlat = originals.flat[key(shards.relativePath(id: asset.id, pathExtension: source.pathExtension))],
               originalFlat.origin.path == flatEntry.origin.path {
                return original
            }
        }
        return nil
    }

    private func addAlbum(
        _ album: Album, path: String, version: PhotoVersion, flat: ShardedFolder, converted: ShardedFolder,
        assetsByID: [String: Asset], names: inout NameAllocator, plan: inout ExportPlan
    ) {
        let assets = album.assetIDs.compactMap { assetsByID[$0] }.filter(options.include)
        if !assets.isEmpty {
            let directory = names.directory(path) { plan.directories.append($0) }
            for asset in assets {
                if let source = asset.sourceURL(for: version) {
                    let base = naming.baseName(for: asset, sourceURL: source)
                    let destination = names.allocate(directory: directory, base: base, pathExtension: source.pathExtension)
                    plan.albumLinks.append(FileLink(
                        source: flat.filePath(id: asset.id, pathExtension: source.pathExtension), destination: destination))

                    if options.convertHeicToJpeg, Self.isHeic(source) {
                        let jpeg = names.allocate(directory: directory, base: base, pathExtension: "jpg")
                        plan.albumLinks.append(FileLink(
                            source: converted.filePath(id: asset.id, pathExtension: "jpg"), destination: jpeg))
                    }
                }
                if let live = asset.liveSourceURL(for: version) {
                    let base = naming.baseName(for: asset, sourceURL: live)
                    let destination = names.allocate(directory: directory, base: base, pathExtension: live.pathExtension)
                    plan.albumLinks.append(FileLink(
                        source: flat.filePath(id: asset.id, pathExtension: live.pathExtension), destination: destination))
                }
            }
        }
        for child in album.children {
            addAlbum(child, path: "\(path)/\(FileNaming.escape(child.name))", version: version, flat: flat,
                     converted: converted, assetsByID: assetsByID, names: &names, plan: &plan)
        }
    }

    static func isHeic(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "heic"
    }
}

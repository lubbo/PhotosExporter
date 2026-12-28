import Foundation

public enum ExportError: Error, CustomStringConvertible {
    case targetMissing(String)
    case targetNotWritable(String)
    case baseExportMissing(String)
    case baseExportOnOtherVolume(base: String, target: String)
    case hardLinksUnsupported(String)
    case insufficientSpace(target: String, needed: UInt64, available: UInt64)

    public var description: String {
        let bytes = { (n: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
        switch self {
        case .targetMissing(let p): return "Target folder \(p) doesn't exist; create it before running the export"
        case .targetNotWritable(let p): return "Target folder \(p) is not writable"
        case .baseExportMissing(let p): return "baseExportPath \(p) doesn't exist"
        case .baseExportOnOtherVolume(let b, let t): return "baseExportPath \(b) is not on the volume of \(t); hard links are impossible"
        case .hardLinksUnsupported(let p): return "The volume of \(p) doesn't support hard links"
        case .insufficientSpace(let t, let n, let a): return "Not enough space on the volume of \(t): needs about \(bytes(n)), \(bytes(a)) available"
        }
    }
}

public struct VolumeInfo: Sendable {
    public var device: dev_t
    public var caseSensitive: Bool
    public var supportsHardLinks: Bool
    public var availableBytes: UInt64?

    public static func of(_ path: String) throws -> VolumeInfo {
        var info = stat()
        guard stat(path, &info) == 0 else { throw FileOperationError("stat", path, errno: errno) }
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [
            .volumeSupportsCaseSensitiveNamesKey, .volumeSupportsHardLinksKey, .volumeAvailableCapacityKey,
        ])
        return VolumeInfo(
            device: info.st_dev,
            caseSensitive: values.volumeSupportsCaseSensitiveNames ?? false,
            supportsHardLinks: values.volumeSupportsHardLinks ?? false,
            availableBytes: values.volumeAvailableCapacity.map { UInt64(max(0, $0)) })
    }
}

public struct DiskProbe: FileProbe {
    public init() {}
    public func size(atPath path: String) -> UInt64? { FileOps.size(path) }
}

/// One export plan's settings.
public struct ExportJob: Sendable {
    public var targetPath: String
    public var mode: any ExportMode
    public var baseExportPath: String?
    public var versions: [PhotoVersion]
    public var convertHeicToJpeg: Bool
    public var include: @Sendable (Asset) -> Bool

    public init(
        targetPath: String, mode: any ExportMode, baseExportPath: String? = nil,
        versions: [PhotoVersion] = PhotoVersion.allCases, convertHeicToJpeg: Bool = false,
        include: @escaping @Sendable (Asset) -> Bool = { _ in true }
    ) {
        self.targetPath = targetPath
        self.mode = mode
        self.baseExportPath = baseExportPath
        self.versions = versions
        self.convertHeicToJpeg = convertHeicToJpeg
        self.include = include
    }
}

/// check → index previous backups → plan → check space → write → publish.
public struct ExportEngine: Sendable {
    private let log = Log("Export")
    public var libraryPath: String
    public var executorOptions: ExecutorOptions
    /// Space kept free on top of the estimate.
    public var spaceMargin: UInt64 = 256 << 20

    public init(libraryPath: String, executorOptions: ExecutorOptions = ExecutorOptions()) {
        self.libraryPath = libraryPath
        self.executorOptions = executorOptions
    }

    public func run(_ job: ExportJob, library: Library, timer: StageTimer) throws {
        let layout = ExportLayout(targetPath: job.targetPath)
        log.info("Start \(job.mode.name) export to \(job.targetPath)")
        let target = try checkTarget(job)

        let previousExports = try timer.measure("index previous backups") {
            try job.mode.previousExportRoots(layout: layout, baseExportPath: job.baseExportPath)
                .filter { FileOps.exists($0) }
                .map { try ExportIndexer.previousExport(at: $0, key: FileNameKey(caseSensitive: target.caseSensitive)) }
        }
        let linkFromLibrary = try job.mode.linksFromLibrary && VolumeInfo.of(libraryPath).device == target.device

        let plan = try timer.measure("plan") {
            try ExportPlanner(options: PlanOptions(
                exportRoot: layout.inProgressPath,
                existingDirectories: [job.targetPath],
                versions: job.versions,
                convertHeicToJpeg: job.convertHeicToJpeg,
                previousExports: previousExports,
                linkFromLibrary: linkFromLibrary,
                fileNameKey: FileNameKey(caseSensitive: target.caseSensitive),
                include: job.include
            ), probe: DiskProbe()).plan(library)
        }
        log.info("Plan: \(plan.directories.count) folders, \(plan.copies.count) copies, \(plan.flatLinks.count) unchanged/linked, "
                 + "\(plan.conversions.count) conversions (\(plan.convertedLinks.count) reused), \(plan.albumLinks.count) album entries")
        try checkSpace(plan, target: target, path: job.targetPath)

        try timer.measure("clear InProgress") {
            try FileOps.removeIfExists(layout.inProgressPath, log: log)
        }
        try ExportExecutor(options: executorOptions).run(plan, timer: timer)
        try timer.measure("publish") {
            try job.mode.finish(layout: layout, versions: job.versions)
        }
        log.info("Finished export to \(job.targetPath)")
    }

    private func checkTarget(_ job: ExportJob) throws -> VolumeInfo {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: job.targetPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ExportError.targetMissing(job.targetPath)
        }
        guard access(job.targetPath, W_OK) == 0 else { throw ExportError.targetNotWritable(job.targetPath) }
        let target = try VolumeInfo.of(job.targetPath)
        guard target.supportsHardLinks else { throw ExportError.hardLinksUnsupported(job.targetPath) }
        if let base = job.baseExportPath {
            guard FileOps.exists(base) else { throw ExportError.baseExportMissing(base) }
            guard try VolumeInfo.of(base).device == target.device else {
                throw ExportError.baseExportOnOtherVolume(base: base, target: job.targetPath)
            }
        }
        return target
    }

    /// Copies, plus JPEGs estimated at twice their HEIC size.
    private func checkSpace(_ plan: ExportPlan, target: VolumeInfo, path: String) throws {
        guard let available = target.availableBytes else { return }
        let jpegs = plan.conversions.reduce(UInt64(0)) { $0 + 2 * (FileOps.size($1.source) ?? 0) }
        let needed = plan.bytesToCopy + jpegs + spaceMargin
        guard needed <= available else {
            throw ExportError.insufficientSpace(target: path, needed: needed, available: available)
        }
    }
}

/// Reads an existing backup's `.flat` / `.converted` folders once into in-memory indexes.
enum ExportIndexer {
    static func previousExport(at root: String, key: FileNameKey) throws -> PreviousExport {
        var previous = PreviousExport(root: root)
        for version in PhotoVersion.allCases {
            if let index = try folderIndex(ExportLayout.flatPath(root, version), key: key) { previous.flat[version] = index }
            if let index = try folderIndex(ExportLayout.convertedPath(root, version), key: key) { previous.converted[version] = index }
        }
        return previous
    }

    /// Shard count = highest numeric subfolder + 1, as legacy derived it.
    static func folderIndex(_ path: String, key: FileNameKey) throws -> FolderIndex? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let children = try FileManager.default.contentsOfDirectory(atPath: path)
        let countSubFolders = children.compactMap { Int($0) }.map { $0 + 1 }.max() ?? 0

        // relative paths straight from the enumerator: `path` may run through a symlink (Latest)
        var sizes: [String: UInt64] = [:]
        guard let enumerator = FileManager.default.enumerator(atPath: path) else { return nil }
        while let relative = enumerator.nextObject() as? String {
            let attributes = enumerator.fileAttributes
            let type = attributes?[.type] as? FileAttributeType
            if (relative as NSString).lastPathComponent.hasPrefix(".") {
                if type == .typeDirectory { enumerator.skipDescendants() }
                continue
            }
            guard type == .typeRegular, let size = (attributes?[.size] as? NSNumber)?.uint64Value else { continue }
            sizes[key(relative)] = size
        }
        return FolderIndex(folder: ShardedFolder(path: path, countSubFolders: countSubFolders), sizes: sizes)
    }
}

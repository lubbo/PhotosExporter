import Foundation
@testable import PhotosExporterCore

enum FakeFSError: Error, CustomStringConvertible {
    case missing(String)
    case exists(String)
    case noParent(String)

    var description: String {
        switch self {
        case .missing(let p): return "missing: \(p)"
        case .exists(let p): return "already exists: \(p)"
        case .noParent(let p): return "parent directory missing: \(p)"
        }
    }
}

/// In-memory volume with hard links, compared like the target volume (`FileNameKey`).
/// Value type: copying it snapshots the whole disk.
struct FakeFileSystem: Sendable {
    struct Node: Sendable, Equatable {
        var content: String
        var size: UInt64
        var tags: [String]?
        var modificationDate: Date?
        /// Existed before the export under test (Photos library, previous backups).
        var preexisting: Bool
    }

    struct FileEntry: Sendable {
        var path: String
        var inode: Int
    }

    let key: FileNameKey
    private(set) var files: [String: FileEntry] = [:]
    private(set) var directories: [String: String] = [:]
    private(set) var nodes: [Node] = []

    init(caseSensitive: Bool = false) {
        key = FileNameKey(caseSensitive: caseSensitive)
        directories[key("/")] = "/"
    }

    static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    /// `path` as the volume would list it: the parent's existing spelling plus the new name.
    func canonical(_ path: String) -> String {
        let parent = Self.parent(path)
        guard parent != path, let existing = directories[key(parent)] else { return path }
        let name = (path as NSString).lastPathComponent
        return existing == "/" ? "/\(name)" : "\(existing)/\(name)"
    }

    func isDirectory(_ path: String) -> Bool { directories[key(path)] != nil }
    func isFile(_ path: String) -> Bool { files[key(path)] != nil }
    func exists(_ path: String) -> Bool { isDirectory(path) || isFile(path) }
    func node(_ path: String) -> Node? { files[key(path)].map { nodes[$0.inode] } }
    func size(_ path: String) -> UInt64? { node(path)?.size }
    func content(_ path: String) -> String? { node(path)?.content }

    mutating func makeDirectory(_ path: String) throws {
        guard !exists(path) else { throw FakeFSError.exists(path) }
        guard isDirectory(Self.parent(path)) else { throw FakeFSError.noParent(path) }
        directories[key(path)] = canonical(path)
    }

    /// `mkdir -p`
    mutating func makeDirectories(_ path: String) {
        var current = ""
        for component in path.split(separator: "/") {
            current += "/\(component)"
            if !exists(current) { directories[key(current)] = canonical(current) }
        }
    }

    @discardableResult
    mutating func addFile(_ path: String, content: String? = nil, size: UInt64, preexisting: Bool = true) -> String {
        makeDirectories(Self.parent(path))
        nodes.append(Node(content: content ?? path, size: size, preexisting: preexisting))
        files[key(path)] = FileEntry(path: canonical(path), inode: nodes.count - 1)
        return path
    }

    /// Replaces a file's content with new bytes (a new inode, as Photos does when it rewrites a resource).
    mutating func replaceFile(_ path: String, content: String, size: UInt64) {
        files[key(path)] = nil
        addFile(path, content: content, size: size)
    }

    private func checkDestination(_ destination: String) throws {
        guard !exists(destination) else { throw FakeFSError.exists(destination) }
        guard isDirectory(Self.parent(destination)) else { throw FakeFSError.noParent(destination) }
    }

    mutating func link(_ source: String, to destination: String) throws {
        guard let entry = files[key(source)] else { throw FakeFSError.missing(source) }
        try checkDestination(destination)
        files[key(destination)] = FileEntry(path: canonical(destination), inode: entry.inode)
    }

    mutating func copy(_ source: String, to destination: String) throws {
        guard let node = node(source) else { throw FakeFSError.missing(source) }
        try checkDestination(destination)
        nodes.append(Node(content: node.content, size: node.size, preexisting: false))
        files[key(destination)] = FileEntry(path: canonical(destination), inode: nodes.count - 1)
    }

    mutating func write(_ destination: String, content: String) throws {
        try checkDestination(destination)
        nodes.append(Node(content: content, size: UInt64(content.utf8.count), preexisting: false))
        files[key(destination)] = FileEntry(path: canonical(destination), inode: nodes.count - 1)
    }

    mutating func setTags(_ path: String, _ tags: [String]) throws {
        guard let entry = files[key(path)] else { throw FakeFSError.missing(path) }
        nodes[entry.inode].tags = tags
    }

    mutating func setModificationDate(_ path: String, _ date: Date) throws {
        guard let entry = files[key(path)] else { throw FakeFSError.missing(path) }
        nodes[entry.inode].modificationDate = date
    }

    /// Display names of the direct children of a directory.
    func childNames(_ directory: String) -> [String] {
        let parentKey = key(directory)
        let all = directories.values.map { $0 } + files.values.map(\.path)
        return all.filter { $0 != "/" && key(Self.parent($0)) == parentKey }.map { ($0 as NSString).lastPathComponent }
    }

    func filesUnder(_ root: String) -> [FileEntry] {
        let prefix = key(root) + "/"
        return files.filter { $0.key.hasPrefix(prefix) }.map(\.value)
    }

    func directoriesUnder(_ root: String) -> [String] {
        let prefix = key(root) + "/"
        return directories.filter { $0.key.hasPrefix(prefix) }.map(\.value)
    }

    /// Everything a backup reader would see in an existing export, as the planner's index.
    func previousExport(at root: String) -> PreviousExport {
        var previous = PreviousExport(root: root)
        for version in PhotoVersion.allCases {
            if let index = folderIndex(ExportLayout.flatPath(root, version)) { previous.flat[version] = index }
            if let index = folderIndex(ExportLayout.convertedPath(root, version)) { previous.converted[version] = index }
        }
        return previous
    }

    private func folderIndex(_ path: String) -> FolderIndex? {
        guard isDirectory(path) else { return nil }
        let count = childNames(path).compactMap { Int($0) }.map { $0 + 1 }.max() ?? 0
        var sizes: [String: UInt64] = [:]
        for entry in filesUnder(path) {
            sizes[key(String(entry.path.dropFirst(path.count + 1)))] = nodes[entry.inode].size
        }
        return FolderIndex(folder: ShardedFolder(path: path, countSubFolders: count), sizes: sizes)
    }
}

struct FakeProbe: FileProbe {
    let fs: FakeFileSystem
    func size(atPath path: String) -> UInt64? { fs.size(path) }
}

extension FakeFileSystem {
    /// Runs a plan in executor phase order.
    mutating func apply(_ plan: ExportPlan) throws {
        for directory in plan.directories { try makeDirectory(directory) }
        for copy in plan.copies { try self.copy(copy.source, to: copy.destination) }
        for link in plan.flatLinks { try self.link(link.source, to: link.destination) }
        for conversion in plan.conversions {
            guard let source = content(conversion.source) else { throw FakeFSError.missing(conversion.source) }
            try write(conversion.destination, content: "jpeg:\(source)")
        }
        for link in plan.convertedLinks { try self.link(link.source, to: link.destination) }
        for link in plan.albumLinks { try self.link(link.source, to: link.destination) }
        for tag in plan.tags { try setTags(tag.path, tag.tags) }
        for date in plan.dates { try setModificationDate(date.path, date.modificationDate) }
    }

    struct Observed: Equatable, CustomStringConvertible {
        var content: String
        var tags: [String]?
        /// Only for files created by the export; library and previous-backup files keep their dates.
        var modificationDate: Date?
        /// Every path sharing the inode, `.converted` excluded; nil for converted JPEGs, which legacy wrote per album.
        var linkGroup: [String]?

        var description: String {
            "\(content) tags=\(tags ?? []) date=\(modificationDate.map { "\($0.timeIntervalSince1970)" } ?? "-") links=\(linkGroup ?? [])"
        }
    }

    /// The tree under `root` as an export comparison sees it. `.converted` folders are new and excluded.
    func observe(_ root: String) -> (files: [String: Observed], directories: Set<String>) {
        let isConverted: (String) -> Bool = { $0.contains("/\(ExportLayout.convertedFolderName)") }
        var byInode: [Int: [String]] = [:]
        for entry in files.values where !isConverted(entry.path) {
            byInode[entry.inode, default: []].append(entry.path)
        }
        var result: [String: Observed] = [:]
        for entry in filesUnder(root) where !isConverted(entry.path) {
            let node = nodes[entry.inode]
            let isJpegConversion = node.content.hasPrefix("jpeg:")
            result[entry.path] = Observed(
                content: node.content,
                tags: node.tags,
                modificationDate: node.preexisting ? nil : node.modificationDate,
                linkGroup: isJpegConversion ? nil : byInode[entry.inode]?.sorted())
        }
        return (result, Set(directoriesUnder(root).filter { !isConverted($0) }))
    }
}

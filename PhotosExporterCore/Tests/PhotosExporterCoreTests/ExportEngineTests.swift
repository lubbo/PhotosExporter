import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PhotosExporterCore

/// End-to-end on a real temporary folder: plan, write, publish.
@Suite(.serialized)
final class ExportEngineTests {
    let root: String
    let lib: String
    let target: String
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    var assets: [Asset] = []

    init() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("PhotosExporterTests-\(UUID().uuidString)")
        lib = "\(root)/lib"
        target = "\(root)/target"
        try FileManager.default.createDirectory(atPath: "\(lib)/originals", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)

        try addAsset("A", ext: "jpg", keywords: ["family"])
        try addAsset("B", ext: "heic", title: "Beach")
        try addAsset("C", ext: "jpg")
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(lib)/originals")
        try? FileManager.default.removeItem(atPath: root)
    }

    func addAsset(_ id: String, ext: String, title: String? = nil, keywords: [String] = []) throws {
        let path = "\(lib)/originals/\(id).\(ext)"
        if ext == "heic" {
            try Self.writeHeic(to: path)
        } else {
            try Data("jpeg bytes of \(id)".utf8).write(to: URL(fileURLWithPath: path))
        }
        let url = URL(fileURLWithPath: path)
        assets.append(Asset(id: id, creationDate: date, title: title, keywords: keywords, originalURL: url, currentURL: url))
    }

    static func writeHeic(to path: String) throws {
        let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.heic.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw FileOperationError("write heic", path, detail: "failed") }
    }

    var library: Library {
        var library = Library(root: Album(name: "Photos", children: [Album(name: "Trip", assetIDs: ["A", "B"])]), assets: assets)
        library.addUnfiledAssetsToRoot()
        return library
    }

    @discardableResult
    func run(_ mode: any ExportMode, base: String? = nil, versions: [PhotoVersion] = [.originals, .current]) throws -> StageTimer {
        let timer = StageTimer()
        try ExportEngine(libraryPath: lib).run(
            ExportJob(targetPath: target, mode: mode, baseExportPath: base, versions: versions, convertHeicToJpeg: true),
            library: library, timer: timer)
        return timer
    }

    func inode(_ path: String) -> UInt64? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_ino : nil
    }

    func tags(_ path: String) throws -> [String] {
        try URL(fileURLWithPath: path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
    }

    static func name(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: date)
    }

    // MARK: -

    @Test func incrementalRunsLinkUnchangedFilesToLatest() throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let second = first.addingTimeInterval(3600)
        try run(IncrementalMode(now: { first }))

        let backup1 = "\(target)/\(Self.name(first))"
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(target)/Latest") == backup1)
        #expect(!FileOps.exists("\(target)/InProgress"))

        let flatA = "\(backup1)/Originals/.flat/A.jpg"
        let albumA = "\(backup1)/Originals/Photos/Trip/\(Self.name(date)).jpg"
        #expect(inode(flatA) != nil && inode(flatA) == inode(albumA))
        #expect(inode(flatA) != inode("\(lib)/originals/A.jpg"))   // copied, not linked into the library
        #expect(try tags(albumA) == ["family"])
        let modified = try FileManager.default.attributesOfItem(atPath: flatA)[.modificationDate] as? Date
        #expect(modified == date)

        // HEIC: converted once into .converted, linked into the album; current reuses the originals' JPEG
        let jpeg = "\(backup1)/Originals/.converted/B.jpg"
        let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: jpeg) as CFURL, nil)
        #expect(source.flatMap { CGImageSourceGetType($0) as String? } == UTType.jpeg.identifier)
        #expect(inode("\(backup1)/Originals/Photos/Trip/\(Self.name(date)) Beach.jpg") == inode(jpeg))
        #expect(inode("\(backup1)/Current/.converted/B.jpg") == inode(jpeg))
        #expect(inode("\(backup1)/Current/.flat/A.jpg") == inode(flatA))

        // second run: nothing changed → everything hard-linked to the first backup, no conversion
        let timer = try run(IncrementalMode(now: { second }))
        let backup2 = "\(target)/\(Self.name(second))"
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(target)/Latest") == backup2)
        #expect(inode("\(backup2)/Originals/.flat/A.jpg") == inode(flatA))
        #expect(inode("\(backup2)/Originals/.flat/B.heic") == inode("\(backup1)/Originals/.flat/B.heic"))
        #expect(inode("\(backup2)/Originals/.converted/B.jpg") == inode(jpeg))
        #expect(timer.summary.map(\.name).contains("write: copies"))
    }

    @Test func failureLeavesInProgressAndKeepsLatest() throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        try run(IncrementalMode(now: { first }))
        let latest = try FileManager.default.destinationOfSymbolicLink(atPath: "\(target)/Latest")

        try addAsset("D", ext: "jpg")
        chmod("\(lib)/originals/D.jpg", 0)
        defer { chmod("\(lib)/originals/D.jpg", 0o644) }

        #expect {
            try self.run(IncrementalMode(now: { first.addingTimeInterval(60) }))
        } throws: { error in
            (error as? FileOperationError)?.path.contains("D.jpg") == true
        }
        #expect(FileOps.exists("\(target)/InProgress"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(target)/Latest") == latest)
    }

    @Test func snapshotLinksFromLibraryAndDropsFlatFolders() throws {
        try run(SnapshotMode(deleteFlatPath: true))
        let snapshot = "\(target)/Snapshot"
        let albumA = "\(snapshot)/Originals/Photos/Trip/\(Self.name(date)).jpg"
        #expect(inode(albumA) == inode("\(lib)/originals/A.jpg"))   // same volume → hard link into the library
        #expect(!FileOps.exists("\(snapshot)/Originals/.flat"))
        #expect(!FileOps.exists("\(snapshot)/Originals/.converted"))
        #expect(FileOps.exists("\(snapshot)/Originals/Photos/Trip/\(Self.name(date)) Beach.jpg"))
        // library files keep their dates
        let modified = try FileManager.default.attributesOfItem(atPath: "\(lib)/originals/A.jpg")[.modificationDate] as? Date
        #expect(modified != date)

        try run(SnapshotMode(deleteFlatPath: true))   // replaces the snapshot
        #expect(!FileOps.exists("\(target)/InProgress"))
    }

    @Test func preflightRejectsBadTargetsBeforeWriting() throws {
        try FileManager.default.removeItem(atPath: target)
        #expect { try self.run(IncrementalMode()) } throws: {
            if case .targetMissing = $0 as? ExportError { return true }
            return false
        }
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        #expect { try self.run(IncrementalMode(), base: "\(self.root)/nope") } throws: {
            if case .baseExportMissing = $0 as? ExportError { return true }
            return false
        }
        #expect(!FileOps.exists("\(target)/InProgress"))
    }

    @Test func indexerReadsShardsAndSizes() throws {
        let flat = "\(root)/prev/Originals/.flat"
        try FileManager.default.createDirectory(atPath: "\(flat)/0", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(flat)/2", withIntermediateDirectories: true)
        try Data(count: 5).write(to: URL(fileURLWithPath: "\(flat)/2/X.JPG"))
        try Data(count: 1).write(to: URL(fileURLWithPath: "\(flat)/.DS_Store"))
        let key = FileNameKey(caseSensitive: false)
        let previous = try ExportIndexer.previousExport(at: "\(root)/prev", key: key)
        let index = try #require(previous.flat[.originals])
        #expect(index.folder.countSubFolders == 3)
        #expect(index.sizes == [key("2/X.JPG"): 5])
        #expect(previous.flat[.current] == nil)
    }
}

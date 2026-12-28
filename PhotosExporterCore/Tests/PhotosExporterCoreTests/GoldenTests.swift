import Foundation
import Testing
@testable import PhotosExporterCore

/// The planner, applied to a fake disk, must produce the same backup tree as the legacy exporter:
/// same paths (with the same case), contents, tags, dates of new files, and hard-link groups.
/// Intended differences, excluded from the comparison and covered by their own tests:
/// - HEIC conversions land once in `.converted/` and are linked into albums (legacy: one file per album).
/// - Files linked from the Photos library keep their dates (legacy changed them).
struct GoldenTests {
    static let target = "/t"
    static let inProgress = "/t/InProgress"
    static let latest = "/t/Latest"

    // MARK: - fixture

    struct Fixture {
        var fs = FakeFileSystem()
        var assets: [Asset] = []
        var albums: [Album] = []

        mutating func asset(
            _ id: String, ext: String = "jpg", size: UInt64 = 100, date: Date? = Date(timeIntervalSince1970: 1_600_000_000),
            title: String? = nil, filename: String? = nil, keywords: [String] = [],
            edited: String? = nil, derived: Bool = false, live: Bool = false, liveEdited: Bool = false
        ) {
            let original = fs.addFile("/lib/originals/\(id).\(ext)", size: size)
            let current = edited.map { fs.addFile("/lib/renders/\(id)_edit.\($0)", size: size + 7) } ?? original
            assets.append(Asset(
                id: id, creationDate: date, originalFilename: filename ?? "IMG_\(id).\(ext.uppercased())",
                title: title, keywords: keywords,
                originalURL: URL(fileURLWithPath: original),
                currentURL: URL(fileURLWithPath: current),
                derivedURL: derived ? URL(fileURLWithPath: fs.addFile("/lib/derivatives/\(id)_1_100_o.jpeg", size: size / 2)) : nil,
                originalLiveURL: live ? URL(fileURLWithPath: fs.addFile("/lib/originals/\(id)_3.mov", size: size * 3)) : nil,
                currentLiveURL: liveEdited ? URL(fileURLWithPath: fs.addFile("/lib/renders/\(id)_3_edit.mov", size: size * 3 + 1)) : nil))
        }

        var library: Library {
            var library = Library(root: Album(name: "Photos", children: albums), assets: assets)
            library.addUnfiledAssetsToRoot()
            return library
        }
    }

    struct Mode {
        var versions: [PhotoVersion] = PhotoVersion.allCases
        var convert = false
        var base: String?
        var incremental = true
        var linkFromLibrary = false
        var exportRoot = GoldenTests.inProgress
        var include: @Sendable (Asset) -> Bool = { !$0.keywords.contains("private") }
    }

    /// Runs both implementations on copies of `fs`; returns the planner's disk and plan.
    @discardableResult
    static func compare(_ fs: FakeFileSystem, _ library: Library, _ mode: Mode,
                        sourceLocation: SourceLocation = #_sourceLocation) throws -> (FakeFileSystem, ExportPlan) {
        var start = fs
        start.makeDirectories(target)

        var legacy = LegacyExporter(fs: start, config: .init(
            exportRoot: mode.exportRoot,
            exportOriginals: mode.versions.contains(.originals),
            exportCurrent: mode.versions.contains(.current),
            exportDerived: mode.versions.contains(.derived),
            convertHeic2Jpg: mode.convert,
            baseExportPath: mode.base,
            latestPath: mode.incremental && start.isDirectory(latest) ? latest : nil,
            linkFromLibrary: mode.linkFromLibrary,
            include: mode.include), library: library)
        try legacy.run()

        let previous = ([mode.base] + [mode.incremental ? latest : nil])
            .compactMap { $0 }.filter { start.isDirectory($0) }.map { start.previousExport(at: $0) }
        let plan = try ExportPlanner(options: PlanOptions(
            exportRoot: mode.exportRoot, existingDirectories: [target], versions: mode.versions,
            convertHeicToJpeg: mode.convert, previousExports: previous, linkFromLibrary: mode.linkFromLibrary,
            fileNameKey: start.key, include: mode.include), probe: FakeProbe(fs: start)).plan(library)
        var planned = start
        try planned.apply(plan)

        let expected = legacy.fs.observe(mode.exportRoot)
        let actual = planned.observe(mode.exportRoot)
        #expect(actual.directories == expected.directories,
                "dirs only legacy: \(expected.directories.subtracting(actual.directories).sorted()), only planner: \(actual.directories.subtracting(expected.directories).sorted())",
                sourceLocation: sourceLocation)
        let paths = Set(expected.files.keys).union(actual.files.keys).sorted()
        let diffs = paths.filter { expected.files[$0] != actual.files[$0] }.map {
            "\($0)\n  legacy:  \(expected.files[$0].map(\.description) ?? "-")\n  planner: \(actual.files[$0].map(\.description) ?? "-")"
        }
        #expect(diffs.isEmpty, "\(diffs.count) files differ:\n\(diffs.prefix(10).joined(separator: "\n"))", sourceLocation: sourceLocation)
        #expect(!expected.files.isEmpty, sourceLocation: sourceLocation)
        return (planned, plan)
    }

    static func dateTitle(_ date: Date, _ suffix: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return "\(formatter.string(from: date)) \(suffix)"
    }

    /// A library touching every naming and layout rule.
    static func richFixture() -> Fixture {
        var f = Fixture()
        let d6 = Date(timeIntervalSince1970: 1_588_320_000)
        f.asset("A1")
        f.asset("A2", edited: "jpeg", derived: true)                           // same date as A1 → "(1)"
        f.asset("A3", ext: "heic", title: "Beach.HEIC", edited: "jpeg", derived: true)
        f.asset("A4", ext: "HEIC", live: true)                                 // live photo, upper-case extension
        f.asset("A4E", ext: "heic", live: true, liveEdited: true)              // edited live video
        f.asset("A5", ext: "tif", filename: "Scan 001.tif", keywords: ["export-no-date", "family"])
        f.asset("A6", date: d6, title: dateTitle(d6, "Party"))                 // date prefix stripped
        f.asset("A7", keywords: ["private"])                                   // filtered out
        f.asset("A8", title: "fullsizeoutput_12.jpeg")
        f.asset("A9", title: "a/b", keywords: ["x", "y"])                      // escaped
        f.asset("A10")                                                         // in no album
        f.asset("A11", date: nil, title: "Sun")
        f.asset("A12", date: nil, title: "sun")                                // collides with A11 on HFS+
        f.asset("A13", ext: "mov", size: 5000, title: "Clip.MOV")
        f.asset("A14", date: nil)                                              // no title, no date → empty name
        f.albums = [
            Album(name: "Trips", children: [
                Album(name: "Rome/2020", assetIDs: ["A1", "A2", "A3", "A4", "A4E"]),
                Album(name: "rome, 2020", assetIDs: ["A1", "A6"]),             // same folder as above on HFS+
            ]),
            Album(name: "Misc", assetIDs: ["A5", "A6", "A7", "A8", "A9", "A11", "A12", "A13", "A14", "A3", "A3"]),
            Album(name: "Hidden", assetIDs: ["A7"]),                           // only filtered assets → not created
            Album(name: "Ghost", assetIDs: ["missing"]),
        ]
        return f
    }

    // MARK: - scenarios

    @Test func firstIncrementalRun() throws {
        let f = Self.richFixture()
        try Self.compare(f.fs, f.library, Mode())
    }

    @Test func firstRunWithHeicConversion() throws {
        let f = Self.richFixture()
        let (_, plan) = try Self.compare(f.fs, f.library, Mode(convert: true))
        // one conversion per HEIC asset and version, not per album entry
        let heic = f.assets.filter { $0.originalURL!.pathExtension.lowercased() == "heic" }.count
        #expect(plan.conversions.count + plan.convertedLinks.count <= heic * 3)
        #expect(Set(plan.conversions.map(\.destination)).count == plan.conversions.count)
    }

    @Test func singleVersions() throws {
        let f = Self.richFixture()
        for versions: [PhotoVersion] in [[.originals], [.current], [.derived], [.current, .derived]] {
            try Self.compare(f.fs, f.library, Mode(versions: versions, convert: true))
        }
    }

    @Test func caseSensitiveVolume() throws {
        var f = Self.richFixture()
        var fs = FakeFileSystem(caseSensitive: true)
        for entry in f.fs.files.values { fs.addFile(entry.path, content: f.fs.nodes[entry.inode].content, size: f.fs.nodes[entry.inode].size) }
        f.fs = fs
        try Self.compare(f.fs, f.library, Mode(convert: true))
    }

    @Test func secondIncrementalRunLinksUnchangedAndCopiesChanged() throws {
        var f = Self.richFixture()
        let (afterFirst, _) = try Self.compare(f.fs, f.library, Mode(convert: true, exportRoot: Self.latest))

        // edits since the first backup
        f.fs = afterFirst
        f.fs.replaceFile("/lib/renders/A2_edit.jpeg", content: "A2 re-edited", size: 999)   // changed size
        f.fs.replaceFile("/lib/originals/A1.jpg", content: "A1 same size", size: 100)      // same size: still linked
        f.asset("NEW", ext: "heic")
        f.assets.removeAll { $0.id == "A10" }
        f.albums[1].assetIDs.append("NEW")

        let (_, plan) = try Self.compare(f.fs, f.library, Mode(convert: true))
        #expect(plan.copies.map(\.source).sorted() == ["/lib/originals/NEW.heic", "/lib/renders/A2_edit.jpeg"])
        // unchanged HEIC: JPEG from Latest reused, not converted again
        #expect(plan.conversions.allSatisfy { $0.source.contains("NEW") })
        #expect(plan.convertedLinks.contains { $0.source.hasPrefix("\(Self.latest)/Originals/.converted/") })
    }

    @Test func baseExportTakesPriorityOverLatestAndFallsThroughOnSizeChange() throws {
        var f = Self.richFixture()
        let (afterBase, _) = try Self.compare(f.fs, f.library, Mode(exportRoot: "/base"))
        f.fs = afterBase
        f.fs.replaceFile("/lib/originals/A5.tif", content: "A5 v2", size: 4242)
        let (afterLatest, _) = try Self.compare(f.fs, f.library, Mode(base: "/base", exportRoot: Self.latest))
        f.fs = afterLatest
        let (_, plan) = try Self.compare(f.fs, f.library, Mode(base: "/base"))
        #expect(plan.copies.isEmpty)
        #expect(plan.flatLinks.contains { $0.source == "/t/Latest/Originals/.flat/A5.tif" })
        #expect(plan.flatLinks.contains { $0.source == "/base/Originals/.flat/A1.jpg" })
    }

    @Test func snapshotLinkingFromLibrary() throws {
        let f = Self.richFixture()
        let (_, plan) = try Self.compare(f.fs, f.library, Mode(convert: true, incremental: false, linkFromLibrary: true))
        #expect(plan.copies.isEmpty)
        // intended difference: legacy set modification dates on the Photos library's own files
        #expect(plan.dates.isEmpty)
    }

    @Test func snapshotCopyingWithBase() throws {
        var f = Self.richFixture()
        let (afterBase, _) = try Self.compare(f.fs, f.library, Mode(exportRoot: "/base"))
        f.fs = afterBase
        f.fs.makeDirectories(Self.latest)   // snapshot mode must ignore Latest
        try Self.compare(f.fs, f.library, Mode(base: "/base", incremental: false))
    }

    @Test func shardedFlatFoldersLinkAgainstUnshardedPrevious() throws {
        var f = Fixture()
        for i in 0..<12_001 {
            f.asset(String(format: "S%05d", i), size: UInt64(10 + i % 7), date: Date(timeIntervalSince1970: 1_600_000_000 + Double(i)))
        }
        f.albums = [Album(name: "Some", assetIDs: (0..<50).map { String(format: "S%05d", $0 * 3) })]
        let small = Library(root: Album(name: "Photos", assetIDs: f.assets.prefix(100).map(\.id)), assets: Array(f.assets.prefix(100)))
        let (afterFirst, _) = try Self.compare(f.fs, small, Mode(versions: [.originals], exportRoot: Self.latest))
        f.fs = afterFirst
        let (_, plan) = try Self.compare(f.fs, f.library, Mode(versions: [.originals]))
        #expect(plan.directories.contains("/t/InProgress/Originals/.flat/1"))
        #expect(plan.flatLinks.count == 100)
    }

    @Test func nameAllocatorMatchesFirstFreeSuffix() {
        // reference: legacy `while fileExists { "(i)" }` against everything allocated so far
        var allocator = NameAllocator(key: FileNameKey(caseSensitive: false))
        var taken = Set<String>()
        let bases = ["a", "A", "a (1)", "a (2)", "b", "a", "a (1)", "A", "a", "b (1)", "B"]
        for round in 0..<40 {
            let base = bases[round % bases.count]
            var expected = "\(base).jpg"
            var i = 1
            while taken.contains(expected.lowercased()) {
                expected = "\(base) (\(i)).jpg"
                i += 1
            }
            taken.insert(expected.lowercased())
            #expect(allocator.allocate(directory: "/d", base: base, pathExtension: "jpg") == "/d/\(expected)")
        }
    }

    @Test func plannerIsLinearForSameSecondBursts() throws {
        var f = Fixture()
        for i in 0..<20_000 { f.asset(String(format: "B%05d", i)) }   // all share one date → one base name
        var fs = f.fs
        fs.makeDirectories(Self.target)
        let clock = ContinuousClock.now
        let plan = try ExportPlanner(options: PlanOptions(
            exportRoot: Self.inProgress, existingDirectories: [Self.target], versions: [.originals],
            convertHeicToJpeg: false, previousExports: [], linkFromLibrary: false,
            fileNameKey: fs.key, include: { _ in true }), probe: FakeProbe(fs: fs)).plan(f.library)
        #expect(ContinuousClock.now - clock < .seconds(5))
        #expect(plan.albumLinks.last?.destination.hasSuffix(" (19999).jpg") == true)
    }

    @Test func emptyLibraryIsAnError() {
        #expect(throws: PlanningError.self) {
            try ExportPlanner(options: PlanOptions(
                exportRoot: Self.inProgress, existingDirectories: [Self.target], versions: [.originals],
                convertHeicToJpeg: false, previousExports: [], linkFromLibrary: false,
                fileNameKey: FileNameKey(caseSensitive: false), include: { _ in true }),
                probe: FakeProbe(fs: FakeFileSystem())).plan(Library(root: Album(name: "Photos"), assets: []))
        }
    }
}

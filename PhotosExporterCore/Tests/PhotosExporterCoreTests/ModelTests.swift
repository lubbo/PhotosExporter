import Foundation
import Testing
@testable import PhotosExporterCore

struct ModelTests {
    @Test func djb2MatchesLegacyImplementation() {
        // legacy: unicodeScalars.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) }, then abs(hash) % n
        let id = "E8EC3306-329B-4C21-BE25-DA806A0DA8D4"
        let legacy = id.unicodeScalars.map { $0.value }.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) }
        #expect(ShardedFolder.djb2(id) == legacy)
        for n in 1...7 {
            #expect(ShardedFolder.shard(of: id, count: n) == abs(legacy) % n)
        }
    }

    @Test func shardedPaths() {
        let flat = ShardedFolder(path: "/t/InProgress/Originals/.flat", countSubFolders: 0)
        #expect(flat.filePath(id: "A", pathExtension: "jpg") == "/t/InProgress/Originals/.flat/A.jpg")
        let sharded = ShardedFolder(path: "/f", countSubFolders: 3)
        let shard = ShardedFolder.shard(of: "A", count: 3)
        #expect(sharded.filePath(id: "A", pathExtension: "heic") == "/f/\(shard)/A.heic")
    }

    @Test func fileNameKeyFoldsCaseAndNormalization() {
        let insensitive = FileNameKey(caseSensitive: false)
        #expect(insensitive("IMG.JPG") == insensitive("img.jpg"))
        #expect(insensitive("Caf\u{00E9}") == insensitive("Cafe\u{0301}"))
        let sensitive = FileNameKey(caseSensitive: true)
        #expect(sensitive("IMG.JPG") != sensitive("img.jpg"))
        #expect(sensitive("Caf\u{00E9}") == sensitive("Cafe\u{0301}"))
    }

    @Test func unfiledAssetsGoToRootInFetchOrder() {
        var library = Library(
            root: Album(name: "Photos", children: [Album(name: "A", assetIDs: ["2"])]),
            assets: ["1", "2", "3"].map { Asset(id: $0) })
        library.addUnfiledAssetsToRoot()
        #expect(library.root.assetIDs == ["1", "3"])
    }

    @Test func liveSourceFallsBackToOriginal() {
        let original = URL(fileURLWithPath: "/o.mov")
        let asset = Asset(id: "x", originalLiveURL: original)
        #expect(asset.liveSourceURL(for: .current) == original)
        #expect(asset.liveSourceURL(for: .derived) == original)
        #expect(asset.liveSourceURL(for: .originals) == original)
    }
}

import Foundation
import Photos

public enum PhotoLibraryError: Error, CustomStringConvertible {
    case systemLibraryPathNotFound
    case notAuthorized

    public var description: String {
        switch self {
        case .systemLibraryPathNotFound: return "System Photos library path not found"
        case .notAuthorized: return "Not authorized to access the Photos library"
        }
    }
}

public protocol PhotoLibraryReader: Sendable {
    func read() async throws -> Library
}

/// Reads assets and albums via PhotoKit, keywords/titles/fallback paths via Photos.sqlite.
public struct PhotoKitReader: PhotoLibraryReader {
    private let log = Log("PhotoKitReader")
    private let timer: StageTimer

    public init(timer: StageTimer = StageTimer()) {
        self.timer = timer
    }

    public static func systemLibraryPath() throws -> String {
        let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Containers/com.apple.photolibraryd/Data/Library/Preferences/group.com.apple.photolibraryd.private.plist")
        guard let dict = NSDictionary(contentsOf: plist), let path = dict["SystemLibraryPath"] as? String else {
            throw PhotoLibraryError.systemLibraryPathNotFound
        }
        return path
    }

    public func read() async throws -> Library {
        let libraryPath = try Self.systemLibraryPath()
        log.info("Photos library: \(libraryPath)")

        var assets = timer.measure("read assets (PhotoKit)") { readAssets() }
        let root = timer.measure("read albums (PhotoKit)") {
            readAlbums(knownIDs: Set(assets.map(\.id)))
        }
        try timer.measure("read Photos.sqlite") {
            try enrich(&assets, libraryPath: libraryPath)
        }

        var library = Library(root: root, assets: assets)
        library.addUnfiledAssetsToRoot()
        log.info("Read \(assets.count) assets")
        return library
    }

    // MARK: - Assets

    private static func fetchOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = false
        options.includeAssetSourceTypes = [.typeUserLibrary]
        options.wantsIncrementalChangeDetails = false
        return options
    }

    private func readAssets() -> [Asset] {
        let fetchResult = PHAsset.fetchAssets(with: Self.fetchOptions())
        let count = fetchResult.count
        guard count > 0 else { return [] }

        // PHAssetResource lookup dominates; PhotoKit fetches are thread-safe.
        let results = UnsafeMutableBufferPointer<Asset?>.allocate(capacity: count)
        results.initialize(repeating: nil)
        defer { results.deallocate() }
        nonisolated(unsafe) let output = results

        DispatchQueue.concurrentPerform(iterations: count) { i in
            autoreleasepool {
                output[i] = Self.makeAsset(fetchResult.object(at: i), log: log)
            }
        }
        return results.compactMap { $0 }
    }

    private static func makeAsset(_ phAsset: PHAsset, log: Log) -> Asset {
        var asset = Asset(id: zuuid(phAsset.localIdentifier), creationDate: phAsset.creationDate)

        for resource in PHAssetResource.assetResources(for: phAsset) {
            switch resource.type {
            case .photo, .video, .audio:
                if asset.originalURL == nil {
                    asset.originalFilename = resource.originalFilename
                    asset.originalURL = fileURL(of: resource)
                }
            case .fullSizePhoto, .fullSizeVideo:
                // nil → Current falls back to the original (same as an unedited asset)
                asset.currentURL = fileURL(of: resource)
                if asset.currentURL == nil {
                    log.warn("Asset \(asset.id): edited version not on disk, Current uses the original")
                }
            case .pairedVideo:
                asset.originalLiveURL = fileURL(of: resource)
            case .fullSizePairedVideo:
                asset.currentLiveURL = fileURL(of: resource)
                if asset.currentLiveURL == nil {
                    log.warn("Asset \(asset.id): edited live video not on disk, Current uses the original video")
                }
            case .alternatePhoto:
                // prefer the RAW over the JPEG when both were imported as original
                if resource.uniformTypeIdentifier.contains("raw-image") {
                    asset.originalFilename = resource.originalFilename
                    asset.originalURL = fileURL(of: resource)
                }
            case .adjustmentBasePhoto, .adjustmentBaseVideo, .adjustmentBasePairedVideo, .adjustmentData, .photoProxy:
                break
            @unknown default:
                // 16 = original adjustment data
                if resource.type.rawValue != 16 {
                    log.warn("Unknown asset resource type \(resource.type.rawValue): \(resource)")
                }
            }
        }
        return asset
    }

    /// PhotoKit has no public file URL for resources; `privateFileURL` is what `debugDescription` prints as `fileURL`.
    static func fileURL(of resource: PHAssetResource) -> URL? {
        if resource.responds(to: NSSelectorFromString("privateFileURL")),
           let url = resource.value(forKey: "privateFileURL") as? URL {
            return url
        }
        return debugDescriptionFileURL(resource.debugDescription)
    }

    static func debugDescriptionFileURL(_ description: String) -> URL? {
        guard let open = description.firstIndex(of: "{"),
              let close = description.lastIndex(of: "}"),
              open < close else { return nil }
        for line in description[description.index(after: open)..<close].split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":"), line[..<colon] == "fileURL" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return value == "(null)" ? nil : URL(string: value)
        }
        return nil
    }

    static func zuuid(_ localIdentifier: String) -> String {
        String(localIdentifier.prefix { $0 != "/" })
    }

    // MARK: - Albums

    private final class AlbumNode {
        var name: String
        var collection: PHAssetCollection?
        var assetIDs: [String] = []
        var children: [AlbumNode] = []

        init(name: String, collection: PHAssetCollection? = nil) {
            self.name = name
            self.collection = collection
        }

        func freeze() -> Album {
            Album(name: name, assetIDs: assetIDs, children: children.map { $0.freeze() })
        }
    }

    private func readAlbums(knownIDs: Set<String>) -> Album {
        let root = AlbumNode(name: "Photos")
        var leaves: [AlbumNode] = []

        func walk(_ result: PHFetchResult<PHCollection>, into parent: AlbumNode) {
            result.enumerateObjects { collection, _, _ in
                let name = collection.localizedTitle ?? ""
                if let list = collection as? PHCollectionList {
                    let node = AlbumNode(name: name)
                    parent.children.append(node)
                    walk(PHCollection.fetchCollections(in: list, options: Self.fetchOptions()), into: node)
                } else if let album = collection as? PHAssetCollection {
                    let node = AlbumNode(name: name, collection: album)
                    parent.children.append(node)
                    leaves.append(node)
                } else {
                    log.warn("Unknown collection type: \(name)")
                }
            }
        }
        walk(PHCollectionList.fetchTopLevelUserCollections(with: Self.fetchOptions()), into: root)

        nonisolated(unsafe) let albums = leaves
        DispatchQueue.concurrentPerform(iterations: albums.count) { i in
            autoreleasepool {
                let node = albums[i]
                guard let collection = node.collection else { return }
                let assets = PHAsset.fetchAssets(in: collection, options: Self.fetchOptions())
                var ids: [String] = []
                ids.reserveCapacity(assets.count)
                assets.enumerateObjects { asset, _, _ in
                    ids.append(Self.zuuid(asset.localIdentifier))
                }
                node.assetIDs = ids
            }
        }
        for node in albums {
            let unknown = node.assetIDs.filter { !knownIDs.contains($0) }
            if !unknown.isEmpty {
                log.warn("Album '\(node.name)': \(unknown.count) asset(s) not in library fetch, ignored")
                node.assetIDs.removeAll { !knownIDs.contains($0) }
            }
        }
        return root.freeze()
    }

    // MARK: - SQLite enrichment

    private func enrich(_ assets: inout [Asset], libraryPath: String) throws {
        let db = try PhotosDatabase(libraryPath: libraryPath)
        let keywords = try db.readKeywords()
        let titles = try db.readTitles()
        let originalPaths = try db.readOriginalFilePaths()
        let derivatives = DerivativeIndex(libraryPath: libraryPath)

        for i in assets.indices {
            let id = assets[i].id
            if let k = keywords[id] { assets[i].keywords = k }
            if let t = titles[id] { assets[i].title = t }

            if let relative = originalPaths[id] {
                let absolute = "\(libraryPath)/originals/\(relative)"
                // PhotoKit exposes no URL for some PDFs
                if assets[i].originalURL == nil {
                    assets[i].originalURL = URL(fileURLWithPath: absolute)
                }
            }
            if assets[i].currentURL == nil {
                assets[i].currentURL = assets[i].originalURL
            }
            assets[i].derivedURL = derivatives.url(for: assets[i]) ?? assets[i].currentURL
        }
    }
}

/// Lists `resources/derivatives/<subfolder>` once per subfolder, instead of one stat per asset.
final class DerivativeIndex {
    let base: String
    private var cache: [String: Set<String>] = [:]

    init(libraryPath: String) {
        base = "\(libraryPath)/resources/derivatives"
    }

    func url(for asset: Asset) -> URL? {
        guard let original = asset.originalURL else { return nil }
        let components = original.pathComponents
        guard components.count >= 2 else { return nil }
        let subFolder = components[components.count - 2]
        let name = "\(asset.id)_1_100_o.jpeg"
        guard files(in: subFolder).contains(name) else { return nil }
        return URL(fileURLWithPath: "\(base)/\(subFolder)/\(name)")
    }

    private func files(in subFolder: String) -> Set<String> {
        if let cached = cache[subFolder] { return cached }
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: "\(base)/\(subFolder)")) ?? [])
        cache[subFolder] = names
        return names
    }
}

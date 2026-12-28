import Foundation

public enum PhotoVersion: String, CaseIterable, Sendable {
    case originals
    case current
    case derived

    /// Folder name of this version inside an export.
    public var folderName: String {
        switch self {
        case .originals: return "Originals"
        case .current: return "Current"
        case .derived: return "Derived"
        }
    }
}

public struct Asset: Sendable, Equatable {
    /// ZUUID in Photos.sqlite; first component of the PhotoKit localIdentifier.
    public var id: String
    public var creationDate: Date?
    public var originalFilename: String?
    public var title: String?
    public var keywords: [String]

    public var originalURL: URL?
    public var currentURL: URL?
    public var derivedURL: URL?
    public var originalLiveURL: URL?
    public var currentLiveURL: URL?

    public init(
        id: String,
        creationDate: Date? = nil,
        originalFilename: String? = nil,
        title: String? = nil,
        keywords: [String] = [],
        originalURL: URL? = nil,
        currentURL: URL? = nil,
        derivedURL: URL? = nil,
        originalLiveURL: URL? = nil,
        currentLiveURL: URL? = nil
    ) {
        self.id = id
        self.creationDate = creationDate
        self.originalFilename = originalFilename
        self.title = title
        self.keywords = keywords
        self.originalURL = originalURL
        self.currentURL = currentURL
        self.derivedURL = derivedURL
        self.originalLiveURL = originalLiveURL
        self.currentLiveURL = currentLiveURL
    }

    public func sourceURL(for version: PhotoVersion) -> URL? {
        switch version {
        case .originals: return originalURL
        case .current: return currentURL
        case .derived: return derivedURL
        }
    }

    public func liveSourceURL(for version: PhotoVersion) -> URL? {
        switch version {
        case .originals: return originalLiveURL
        case .current, .derived: return currentLiveURL ?? originalLiveURL
        }
    }

    public func hasKeyword(_ keyword: String) -> Bool {
        keywords.contains(keyword)
    }
}

public struct Album: Sendable, Equatable {
    public var name: String
    public var assetIDs: [String]
    public var children: [Album]

    public init(name: String, assetIDs: [String] = [], children: [Album] = []) {
        self.name = name
        self.assetIDs = assetIDs
        self.children = children
    }
}

public struct Library: Sendable {
    /// Root album ("Photos"); contains top-level albums/folders and all assets that are in no album.
    public var root: Album
    /// All assets, in library fetch order.
    public var assets: [Asset]

    public init(root: Album, assets: [Asset]) {
        self.root = root
        self.assets = assets
    }

    /// Adds every asset not referenced by any album to the root album, in fetch order.
    public mutating func addUnfiledAssetsToRoot() {
        var referenced = Set<String>()
        func collect(_ album: Album) {
            referenced.formUnion(album.assetIDs)
            album.children.forEach(collect)
        }
        collect(root)
        root.assetIDs += assets.lazy.map(\.id).filter { !referenced.contains($0) }
    }
}

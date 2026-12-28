import Foundation
@testable import PhotosExporterCore

/// Statement-by-statement port of the pre-refactor exporter (PhotosExporter / IncrementalPhotosExporter /
/// SnapshotPhotosExporter at 0146a82) onto `FakeFileSystem`. It is the reference the planner is checked against;
/// keep it faithful to the old code, not to the new design.
struct LegacyExporter {
    struct Config {
        /// `inProgressPath`
        var exportRoot: String
        var exportOriginals = true
        var exportCurrent = true
        var exportDerived = true
        var convertHeic2Jpg = false
        var baseExportPath: String?
        /// Incremental mode: `<target>/Latest`. Snapshot mode: nil.
        var latestPath: String?
        /// Snapshot mode with the Photos library on the target volume.
        var linkFromLibrary = false
        var include: (Asset) -> Bool = { _ in true }
    }

    private struct FlatFolderDescriptor {
        var folderName: String
        var countSubFolders: Int
    }

    var fs: FakeFileSystem
    let config: Config
    let library: Library
    private var countSubFolders = 0
    private let assetsByID: [String: Asset]
    private let dateFormatter1: DateFormatter
    private let dateFormatter2: DateFormatter

    init(fs: FakeFileSystem, config: Config, library: Library) {
        self.fs = fs
        self.config = config
        self.library = library
        assetsByID = Dictionary(library.assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // legacy created both formatters per call; same settings, cached for test speed
        dateFormatter1 = DateFormatter()
        dateFormatter1.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        dateFormatter2 = DateFormatter()
        dateFormatter2.dateFormat = "yyyy-MM-dd HH-mm-ss"
    }

    private var inProgressPath: String { config.exportRoot }

    mutating func run() throws {
        countSubFolders = library.assets.count / 6000
        fs.makeDirectories(inProgressPath)

        try exportFoldersFlat()

        let root = library.root
        for (enabled, version) in [(config.exportOriginals, PhotoVersion.originals),
                                   (config.exportCurrent, .current), (config.exportDerived, .derived)] where enabled {
            try exportFoldersRecursive(
                album: root,
                flatPath: ExportLayout.flatPath(inProgressPath, version),
                targetPath: "\(ExportLayout.versionPath(inProgressPath, version))/\(escapeFileName(root.name))",
                version: version)
        }
    }

    // Incremental: [base, Latest, InProgress/Originals]; Snapshot: [base, InProgress/Originals]
    private mutating func exportFoldersFlat() throws {
        for (enabled, version) in [(config.exportOriginals, PhotoVersion.originals),
                                   (config.exportCurrent, .current), (config.exportDerived, .derived)] where enabled {
            var candidates: [FlatFolderDescriptor] = []
            if let base = config.baseExportPath {
                candidates += flatFolderIfExists(ExportLayout.flatPath(base, version))
            }
            if let latest = config.latestPath {
                candidates += flatFolderIfExists(ExportLayout.flatPath(latest, version))
            }
            if version != .originals && config.exportOriginals {
                candidates += flatFolderIfExists(ExportLayout.flatPath(inProgressPath, .originals))
            }
            try exportFolderFlat(flatPath: ExportLayout.flatPath(inProgressPath, version), candidates: candidates, version: version)
        }
    }

    private func flatFolderIfExists(_ path: String) -> [FlatFolderDescriptor] {
        guard fs.exists(path) else { return [] }
        var last = 0
        for name in fs.childNames(path) where !name.hasPrefix(".") {
            if let number = Int(name), number >= last { last = number + 1 }
        }
        return [FlatFolderDescriptor(folderName: path, countSubFolders: last)]
    }

    private mutating func exportFolderFlat(flatPath: String, candidates: [FlatFolderDescriptor], version: PhotoVersion) throws {
        guard library.assets.contains(where: config.include) else { return }
        fs.makeDirectories(flatPath)
        if countSubFolders > 0 {
            for i in 0...countSubFolders - 1 { fs.makeDirectories("\(flatPath)/\(i)") }
        }
        for asset in library.assets where config.include(asset) {
            try writeFlatFile(asset: asset, flatPath: flatPath, candidates: candidates, sourceUrl: asset.sourceURL(for: version))
            if let live = asset.liveSourceURL(for: version) {
                try writeFlatFile(asset: asset, flatPath: flatPath, candidates: candidates, sourceUrl: live)
            }
        }
    }

    private mutating func writeFlatFile(asset: Asset, flatPath: String, candidates: [FlatFolderDescriptor], sourceUrl: URL?) throws {
        guard let sourceUrl else { return }
        let target = getFlatPath(FlatFolderDescriptor(folderName: flatPath, countSubFolders: countSubFolders), asset, sourceUrl.pathExtension)
        guard !fs.exists(target) else { return }
        if let linkTo = try getLinkToUrl(candidates: candidates, asset: asset, sourceUrl: sourceUrl) {
            try fs.link(linkTo, to: target)
        } else {
            if config.linkFromLibrary {
                try fs.link(sourceUrl.path, to: target)
            } else {
                try fs.copy(sourceUrl.path, to: target)
            }
            if let date = asset.creationDate {
                try fs.setModificationDate(target, date)
            }
        }
        try fs.setTags(target, asset.keywords)
    }

    private func getLinkToUrl(candidates: [FlatFolderDescriptor], asset: Asset, sourceUrl: URL) throws -> String? {
        for candidate in candidates {
            let path = getFlatPath(candidate, asset, sourceUrl.pathExtension)
            if fs.exists(path) {
                guard let sourceSize = fs.size(sourceUrl.path) else { throw FakeFSError.missing(sourceUrl.path) }
                if fs.size(path) == sourceSize { return path }
            }
        }
        return nil
    }

    private mutating func exportFoldersRecursive(album: Album, flatPath: String, targetPath: String, version: PhotoVersion) throws {
        let flatFolder = FlatFolderDescriptor(folderName: flatPath, countSubFolders: countSubFolders)
        let assets = album.assetIDs.compactMap { assetsByID[$0] }
        if assets.contains(where: config.include) {
            fs.makeDirectories(targetPath)
            for asset in assets where config.include(asset) {
                if let source = asset.sourceURL(for: version) {
                    try writeFoto(sourceUrl: source, asset: asset, flatFolder: flatFolder, targetPath: targetPath)
                }
                if let live = asset.liveSourceURL(for: version) {
                    try writeFoto(sourceUrl: live, asset: asset, flatFolder: flatFolder, targetPath: targetPath)
                }
            }
        }
        for child in album.children {
            try exportFoldersRecursive(album: child, flatPath: flatPath,
                                       targetPath: "\(targetPath)/\(escapeFileName(child.name))", version: version)
        }
    }

    private mutating func writeFoto(sourceUrl: URL, asset: Asset, flatFolder: FlatFolderDescriptor, targetPath: String) throws {
        let linkTarget = getFlatPath(flatFolder, asset, sourceUrl.pathExtension)
        let fotoName = getFotoName(asset: asset, sourceUrl: sourceUrl)
        var target = "\(targetPath)/\(fotoName).\(sourceUrl.pathExtension)"
        var i = 1
        while fs.exists(target) {
            target = "\(targetPath)/\(fotoName) (\(i)).\(sourceUrl.pathExtension)"
            i += 1
        }
        try fs.link(linkTarget, to: target)

        if sourceUrl.pathExtension.lowercased() == "heic" && config.convertHeic2Jpg {
            var jpeg = "\(targetPath)/\(fotoName).jpg"
            var i = 1
            while fs.exists(jpeg) {
                jpeg = "\(targetPath)/\(fotoName) (\(i)).jpg"
                i += 1
            }
            guard let source = fs.content(sourceUrl.path) else { throw FakeFSError.missing(sourceUrl.path) }
            try fs.write(jpeg, content: "jpeg:\(source)")
        }
    }

    private func getFlatPath(_ flat: FlatFolderDescriptor, _ asset: Asset, _ pathExtension: String) -> String {
        if flat.countSubFolders > 0 {
            return "\(flat.folderName)/\(abs(djb2(asset.id)) % flat.countSubFolders)/\(asset.id).\(pathExtension)"
        }
        return "\(flat.folderName)/\(asset.id).\(pathExtension)"
    }

    private func djb2(_ s: String) -> Int {
        s.unicodeScalars.map { $0.value }.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) }
    }

    private func getFotoName(asset: Asset, sourceUrl: URL) -> String {
        let exportNoDate = asset.keywords.contains("export-no-date")

        var fotoName = ""
        if let name = asset.title {
            fotoName = name
        } else if exportNoDate {
            fotoName = asset.originalFilename ?? sourceUrl.lastPathComponent
        }

        let extensions: Set = [sourceUrl.pathExtension, asset.originalURL?.pathExtension ?? "",
                               "jpg", "jpeg", "cr2", "png", "tif", "tiff", "heic", "mov"]
        for ext in extensions where fotoName.lowercased().hasSuffix("." + ext.lowercased()) {
            fotoName = String(fotoName.prefix(upTo: fotoName.index(fotoName.endIndex, offsetBy: -ext.count - 1)))
        }

        if fotoName.hasPrefix("fullsizeoutput_") {
            fotoName = ""
        }
        fotoName = escapeFileName(fotoName)

        if !exportNoDate, let date = asset.creationDate {
            let dateTime1 = dateFormatter1.string(from: date)
            let dateTime2 = dateFormatter2.string(from: date)
            if fotoName.starts(with: dateTime1) || fotoName.starts(with: dateTime2) {
                fotoName = String(fotoName.suffix(from: fotoName.index(fotoName.startIndex, offsetBy: dateTime1.count)))
            }
            fotoName = fotoName.count > 0 ? "\(dateTime2) \(fotoName)" : dateTime2
        }
        return fotoName
    }

    private func escapeFileName(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: ", ")
    }
}

import Foundation

/// File names of album entries. Must produce exactly the names of earlier exports.
struct FileNaming: Sendable {
    static let noDateKeyword = "export-no-date"
    private static let strippedExtensions = ["jpg", "jpeg", "cr2", "png", "tif", "tiff", "heic", "mov"]

    // Default locale/calendar/time zone on purpose: existing backups were named that way.
    private let underscoreFormatter: DateFormatter
    private let spaceFormatter: DateFormatter

    init() {
        underscoreFormatter = DateFormatter()
        underscoreFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        spaceFormatter = DateFormatter()
        spaceFormatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
    }

    static func escape(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: ", ")
    }

    /// Base name (without extension) of an album entry for `asset` exported from `sourceURL`.
    func baseName(for asset: Asset, sourceURL: URL) -> String {
        let noDate = asset.hasKeyword(Self.noDateKeyword)

        var name = ""
        if let title = asset.title {
            name = title
        } else if noDate {
            name = asset.originalFilename ?? sourceURL.lastPathComponent
        }

        var extensions: [String] = []
        for ext in [sourceURL.pathExtension, asset.originalURL?.pathExtension ?? ""] + Self.strippedExtensions
        where !ext.isEmpty && !extensions.contains(where: { $0.lowercased() == ext.lowercased() }) {
            extensions.append(ext)
        }
        for ext in extensions where name.lowercased().hasSuffix("." + ext.lowercased()) {
            name = String(name.dropLast(ext.count + 1))
        }

        if name.hasPrefix("fullsizeoutput_") {
            name = ""
        }
        name = Self.escape(name)

        if !noDate, let date = asset.creationDate {
            let underscore = underscoreFormatter.string(from: date)
            let space = spaceFormatter.string(from: date)
            if name.hasPrefix(underscore) || name.hasPrefix(space) {
                name = String(name.dropFirst(underscore.count))
            }
            name = name.isEmpty ? space : "\(space) \(name)"
        }
        return name
    }
}

/// Allocates unique names per directory the way the target volume compares them.
struct NameAllocator {
    private let key: FileNameKey
    private var used: [String: Set<String>] = [:]
    /// Next suffix to try per `<directory>/<base>.<ext>`: names are never freed, so the first free n only grows.
    private var nextSuffix: [String: Int] = [:]
    /// Normalized directory path → path as first created (later albums differing only in case share it).
    private var canonicalDirectories: [String: String] = [:]

    init(key: FileNameKey) {
        self.key = key
    }

    /// Returns the already-known directory equal to `path` on the target volume, or registers `path`.
    /// `created` is called for every path component not known yet, parents first.
    mutating func directory(_ path: String, created: (String) -> Void) -> String {
        var canonical = ""
        for component in path.split(separator: "/") {
            let candidate = "\(canonical)/\(component)"
            let candidateKey = key(candidate)
            if let existing = canonicalDirectories[candidateKey] {
                canonical = existing
            } else {
                canonicalDirectories[candidateKey] = candidate
                canonical = candidate
                created(candidate)
            }
        }
        return canonical
    }

    /// Marks `path` and its ancestors as existing without reporting them as created.
    mutating func registerExisting(_ path: String) {
        _ = directory(path) { _ in }
    }

    /// `<directory>/<base>.<ext>`, or `<base> (n).<ext>` for the first free n ≥ 1.
    mutating func allocate(directory: String, base: String, pathExtension: String) -> String {
        let dirKey = key(directory)
        let hintKey = "\(dirKey)/\(key("\(base).\(pathExtension)"))"
        var i = nextSuffix[hintKey] ?? 0
        var name = i == 0 ? "\(base).\(pathExtension)" : "\(base) (\(i)).\(pathExtension)"
        while used[dirKey, default: []].contains(key(name)) {
            i += 1
            name = "\(base) (\(i)).\(pathExtension)"
        }
        used[dirKey, default: []].insert(key(name))
        nextSuffix[hintKey] = i + 1
        return "\(directory)/\(name)"
    }
}

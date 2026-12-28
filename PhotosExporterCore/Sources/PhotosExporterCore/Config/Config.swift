import Foundation
import Yams

public enum ConfigError: Error, CustomStringConvertible {
    case invalidYaml(String)
    case missingPlanType(plan: Int)
    case unknownPlanType(plan: Int, type: String)
    case missingTargetFolder(plan: String)

    public var description: String {
        switch self {
        case .invalidYaml(let detail): return "Invalid PhotosExporter.yaml: \(detail)"
        case .missingPlanType(let i): return "Plan #\(i + 1) has no type"
        case .unknownPlanType(let i, let type): return "Plan #\(i + 1) has unknown type \(type)"
        case .missingTargetFolder(let plan): return "Plan \(plan) has no targetFolder"
        }
    }
}

/// `~/Library/Application Support/PhotosExporter/PhotosExporter.yaml`. Keys are those of the legacy format.
public struct Config: Sendable {
    public var plans: [PlanConfig]

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotosExporter/PhotosExporter.yaml")
    }

    /// A missing file is an empty configuration.
    public static func load(from url: URL = defaultURL) throws -> Config {
        guard FileManager.default.fileExists(atPath: url.path) else {
            Log("Config").warn("No configuration at \(url.path)")
            return Config(plans: [])
        }
        return try parse(String(contentsOf: url, encoding: .utf8))
    }

    public static func parse(_ yaml: String) throws -> Config {
        let file: RawFile
        do {
            guard try Yams.compose(yaml: yaml) != nil else { return Config(plans: []) }
            file = try YAMLDecoder().decode(RawFile.self, from: yaml)
        } catch {
            throw ConfigError.invalidYaml("\(error)")
        }
        var plans: [PlanConfig] = []
        for (index, raw) in (file.plans ?? []).enumerated() {
            switch raw.type {
            case nil:
                throw ConfigError.missingPlanType(plan: index)
            case "IncrementalFileSystemExport", "SnapshotFileSystemExport":
                plans.append(PlanConfig(raw, incremental: raw.type == "IncrementalFileSystemExport", index: index))
            case "GooglePhotosExport":
                Log("Config").warn("Plan \(raw.name ?? "#\(index + 1)"): GooglePhotosExport is no longer supported, skipped")
            case let type?:
                throw ConfigError.unknownPlanType(plan: index, type: type)
            }
        }
        return Config(plans: plans)
    }

    // MARK: - file format

    private struct RawFile: Decodable {
        var plans: [RawPlan]?
    }

    fileprivate struct RawPlan: Decodable {
        var type: String?
        var name: String?
        var enabled: Bool?
        var targetFolder: String?
        var baseExportPath: String?
        var exportOriginals: Bool?
        var exportCurrent: Bool?
        var exportDerived: Bool?
        var convertHeic2Jpg: Bool?
        var deleteFlatPath: Bool?
        /// `mediaGroupTypeWhiteList` is accepted and ignored.
        var mediaObjectFilter: RawFilter?
    }

    fileprivate struct RawFilter: Decodable {
        var keywordWhiteList: [String]?
        var keywordBlackList: [String]?
    }
}

public struct PlanConfig: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case incremental
        case snapshot(deleteFlatPath: Bool)
    }

    public var name: String
    public var enabled: Bool
    public var mode: Mode
    public var targetFolder: String?
    public var baseExportPath: String?
    public var exportOriginals: Bool
    public var exportCurrent: Bool
    public var exportDerived: Bool
    public var convertHeic2Jpg: Bool
    /// Export only assets with at least one of these keywords (empty: all).
    public var keywordWhiteList: [String]
    /// Never export assets with any of these keywords.
    public var keywordBlackList: [String]

    fileprivate init(_ raw: Config.RawPlan, incremental: Bool, index: Int) {
        name = raw.name ?? "#\(index + 1)"
        enabled = raw.enabled ?? true
        mode = incremental ? .incremental : .snapshot(deleteFlatPath: raw.deleteFlatPath ?? true)
        targetFolder = raw.targetFolder
        baseExportPath = raw.baseExportPath
        exportOriginals = raw.exportOriginals ?? true
        exportCurrent = raw.exportCurrent ?? true
        exportDerived = raw.exportDerived ?? true
        convertHeic2Jpg = raw.convertHeic2Jpg ?? false
        keywordWhiteList = raw.mediaObjectFilter?.keywordWhiteList ?? []
        keywordBlackList = raw.mediaObjectFilter?.keywordBlackList ?? []
    }

    public var versions: [PhotoVersion] {
        [(exportOriginals, PhotoVersion.originals), (exportCurrent, .current), (exportDerived, .derived)]
            .filter(\.0).map(\.1)
    }

    public func includes(_ asset: Asset) -> Bool {
        if !keywordWhiteList.isEmpty && !keywordWhiteList.contains(where: asset.hasKeyword) { return false }
        return !keywordBlackList.contains(where: asset.hasKeyword)
    }

    public func job() throws -> ExportJob {
        guard let targetFolder else { throw ConfigError.missingTargetFolder(plan: name) }
        let mode: any ExportMode
        switch self.mode {
        case .incremental: mode = IncrementalMode()
        case .snapshot(let deleteFlatPath): mode = SnapshotMode(deleteFlatPath: deleteFlatPath)
        }
        let filter = self
        return ExportJob(targetPath: targetFolder, mode: mode, baseExportPath: baseExportPath, versions: versions,
                         convertHeicToJpeg: convertHeic2Jpg, include: { filter.includes($0) })
    }
}

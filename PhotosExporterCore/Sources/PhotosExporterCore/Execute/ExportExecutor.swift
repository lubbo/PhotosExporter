import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ExecutorOptions: Sendable {
    /// Copies into `.flat`. 1 keeps a spinning disk writing sequentially.
    public var maxConcurrentCopies: Int
    /// Links, tags and dates: metadata-only, cheap to overlap.
    public var maxConcurrentFileOps: Int
    /// HEIC → JPEG: CPU-bound decode/encode plus one write each.
    public var maxConcurrentConversions: Int
    public var jpegQuality: Double

    /// Tuned for an HFS+ hard disk (WD Red) as target.
    public init(maxConcurrentCopies: Int = 1, maxConcurrentFileOps: Int = 8, maxConcurrentConversions: Int = 2, jpegQuality: Double = 0.8) {
        self.maxConcurrentCopies = maxConcurrentCopies
        self.maxConcurrentFileOps = maxConcurrentFileOps
        self.maxConcurrentConversions = maxConcurrentConversions
        self.jpegQuality = jpegQuality
    }
}

/// Executes an `ExportPlan` phase by phase. The first failure stops the export.
public struct ExportExecutor: Sendable {
    private let log = Log("Executor")
    private let options: ExecutorOptions

    public init(options: ExecutorOptions = ExecutorOptions()) {
        self.options = options
    }

    public func run(_ plan: ExportPlan, timer: StageTimer) throws {
        try timer.measure("write: directories") {
            for directory in plan.directories { try FileOps.mkdir(directory) }
        }
        try timer.measure("write: copies") {
            let total = plan.copies.count
            let bytes = ByteCountFormatter.string(fromByteCount: Int64(plan.bytesToCopy), countStyle: .file)
            log.info("Copying \(total) files (\(bytes))")
            try Parallel.forEach(plan.copies, limit: options.maxConcurrentCopies, progress: progress("copied", total, every: 500)) {
                try FileOps.copy($0.source, $0.destination)
            }
        }
        try timer.measure("write: links") {
            try links(plan.flatLinks, "linked to .flat")
            try conversions(plan.conversions)
            try links(plan.convertedLinks, "linked to .converted")
            try links(plan.albumLinks, "linked into albums")
        }
        try timer.measure("write: tags and dates") {
            try Parallel.forEach(plan.tags, limit: options.maxConcurrentFileOps, progress: progress("tagged", plan.tags.count, every: 5000)) {
                try Self.setTags($0)
            }
            try Parallel.forEach(plan.dates, limit: options.maxConcurrentFileOps) { assignment in
                do {
                    try FileManager.default.setAttributes([.modificationDate: assignment.modificationDate], ofItemAtPath: assignment.path)
                } catch {
                    throw FileOperationError("set modification date", assignment.path, detail: "\(error)")
                }
            }
        }
    }

    private func links(_ links: [FileLink], _ label: String) throws {
        try Parallel.forEach(links, limit: options.maxConcurrentFileOps, progress: progress(label, links.count, every: 5000)) {
            try FileOps.link($0.source, $0.destination)
        }
    }

    private func conversions(_ conversions: [HeicConversion]) throws {
        let quality = options.jpegQuality
        try Parallel.forEach(conversions, limit: options.maxConcurrentConversions, progress: progress("converted", conversions.count, every: 200)) {
            try Self.convertToJpeg($0, quality: quality)
        }
    }

    private func progress(_ label: String, _ total: Int, every: Int) -> @Sendable (Int) -> Void {
        let log = self.log
        return { done in
            if done % every == 0 || done == total { log.info("\(label): \(done)/\(total)") }
        }
    }

    /// Skips the write when the file already carries exactly these tags (usual for hard links from a previous export).
    static func setTags(_ assignment: TagAssignment) throws {
        let url = URL(fileURLWithPath: assignment.path)
        do {
            let current = try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            guard current != assignment.tags else { return }
            // URL has no public setter for tags; NSURL does
            try (url as NSURL).setResourceValue(assignment.tags, forKey: .tagNamesKey)
        } catch {
            throw FileOperationError("set tags", assignment.path, detail: "\(error)")
        }
    }

    /// Re-encodes the primary image keeping its metadata and colour space; the JPEG gets the source's creation date.
    static func convertToJpeg(_ conversion: HeicConversion, quality: Double) throws {
        let source = URL(fileURLWithPath: conversion.source)
        let destination = URL(fileURLWithPath: conversion.destination)
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil) else {
            throw FileOperationError("convert", conversion.source, detail: "not a readable image")
        }
        guard let imageDestination = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw FileOperationError("convert", conversion.destination, detail: "cannot create JPEG")
        }
        let properties = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImageFromSource(imageDestination, imageSource, CGImageSourceGetPrimaryImageIndex(imageSource), properties)
        guard CGImageDestinationFinalize(imageDestination) else {
            throw FileOperationError("convert", "\(conversion.source) -> \(conversion.destination)", detail: "JPEG encoding failed")
        }
        do {
            if let created = try FileManager.default.attributesOfItem(atPath: conversion.source)[.creationDate] as? Date {
                try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: conversion.destination)
            }
        } catch {
            throw FileOperationError("set creation date", conversion.destination, detail: "\(error)")
        }
    }
}

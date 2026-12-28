//
//  AppDelegate.swift
//  PhotosExporter
//
//  Created by Andreas Bentele on 21.10.18.
//  Copyright © 2021 Andreas Bentele. All rights reserved.
//

import Cocoa
import Photos
import PhotosExporterCore

/// Headless app (LSUIElement): asks for Photos access, runs every enabled plan, quits.
/// Exit status: 0 all plans succeeded, 1 a plan failed or the configuration is invalid, 2 no Photos access.
@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Log("App")

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let log = self.log
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized else {
                log.error("Not authorized to access the Photos library (status \(status.rawValue)); grant access in System Settings > Privacy & Security > Photos")
                exit(2)
            }
            Task.detached {
                exit(await Self.runExport(log: log))
            }
        }
    }

    private static func runExport(log: Log) async -> Int32 {
        do {
            let failures = try await ExportRunner().run(
                config: try Config.load(), reader: PhotoKitReader(), libraryPath: try PhotoKitReader.systemLibraryPath())
            return failures.isEmpty ? 0 : 1
        } catch {
            log.error("Export aborted: \(error)")
            return 1
        }
    }
}

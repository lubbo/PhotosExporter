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

@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(loggerName: "AppDelegate", logLevel: .info)

    @IBOutlet weak var statusMenuController: StatusMenuController!

    /// `-legacyExporter YES` runs the pre-refactor exporter (baseline for the real-library comparison).
    private var useLegacyExporter: Bool {
        UserDefaults.standard.bool(forKey: "legacyExporter")
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized else {
                self.logger.error("Not authorized to access the photo library. Abort.")
                exit(2)
            }
            if self.useLegacyExporter {
                self.runLegacyExporter()
            } else {
                Task { await self.runExporter() }
            }
        }
    }

    private func runExporter() async {
        do {
            let config = try Config.load()
            let failures = try await ExportRunner().run(
                config: config, reader: PhotoKitReader(), libraryPath: try PhotoKitReader.systemLibraryPath())
            exit(failures.isEmpty ? 0 : 1)
        } catch {
            logger.error("Export aborted: \(error)")
            exit(1)
        }
    }

    private func runLegacyExporter() {
        logger.info("Running the legacy exporter")
        let preferences: Preferences
        do {
            preferences = try PreferencesReader.readPreferencesFile()
        } catch {
            logger.error("Error reading preferences: \(error)")
            exit(1)
        }
        executeAllPlans(preferences: preferences)
        DispatchQueue.main.sync {
            NSApp.terminate(self)
        }
    }

    func executeAllPlans(preferences: Preferences) {
        
        let photosMetadataReader = PhotosMetadataReader()
        photosMetadataReader.readMetadata(completion: {(photosMetadata: PhotosMetadata) in

            photosMetadata.rootCollection.printYaml(indent: 0)

            for plan in preferences.plans {
                // separator for multiple export jobs
                self.logger.info("")
                self.logger.info("=====================================================================")
                self.logger.info("")

                if plan.enabled {
                    self.logger.info("Start export using plan:\n\(plan.toYaml(indent: 10))")
                    do {
                        let photosExporter = try PhotosExporterFactory.createPhotosExporter(plan: plan)
                        photosExporter.exportPhotos(photosMetadata: photosMetadata)
                    } catch {
                        print("Error exporting photos for plan: \(String(describing: plan.name)); error: \(error)")
                    }
                } else {
                    self.logger.info("Ignore disabled plan: \(String(describing: plan.name))")
                }
            }
        });
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        
    }
    
}


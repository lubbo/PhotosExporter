import Foundation
import Testing
@testable import PhotosExporterCore

/// Fixtures follow the legacy PreferencesReaderTest and the shape of real configuration files.
struct ConfigTests {
    @Test func emptyDocuments() throws {
        #expect(try Config.parse("").plans.isEmpty)
        #expect(try Config.parse("---\nplans:").plans.isEmpty)
    }

    @Test func legacyDefaultsAndEmptyFilterLists() throws {
        let config = try Config.parse("""
        ---
        plans:
          -
            type: IncrementalFileSystemExport
            name: Incremental export example
            mediaObjectFilter:
              mediaGroupTypeWhiteList:
              keywordWhiteList:
              keywordBlackList:
            targetFolder: /Volumes/test
        """)
        let plan = try #require(config.plans.first)
        #expect(plan.name == "Incremental export example")
        #expect(plan.mode == .incremental)
        #expect(plan.enabled)
        #expect(plan.targetFolder == "/Volumes/test")
        #expect(plan.versions == [.originals, .current, .derived])
        #expect(!plan.convertHeic2Jpg)
        #expect(plan.includes(Asset(id: "x")))
    }

    @Test func realWorldFileWithIgnoredKeys() throws {
        let config = try Config.parse("""
        ---
        plans:
          -
            type: SnapshotFileSystemExport
            enabled: true
            name: Big Library
            baseExportPath: /Volumes/Red/base
            targetFolder: /Volumes/Red/snap
            deleteFlatPath: false
            exportOriginals: false
            exportDerived: false
            exportCurrent: true
            convertHeic2Jpg: false
          -
            type: IncrementalFileSystemExport
            enabled: false
            name: Incremental Library
            targetFolder: /Volumes/Red/inc
            deleteFlatPath: false
            convertHeic2Jpg: true
            mediaObjectFilter:
              mediaGroupTypeWhiteList:
                - com.apple.Photos.Album
              keywordWhiteList:
                - family
                - trip
              keywordBlackList:
                - private
          -
            type: GooglePhotosExport
            name: Google photos example
        """)
        #expect(config.plans.count == 2)
        let snapshot = config.plans[0]
        #expect(snapshot.mode == .snapshot(deleteFlatPath: false))
        #expect(snapshot.versions == [.current])
        #expect(snapshot.baseExportPath == "/Volumes/Red/base")

        let incremental = config.plans[1]
        #expect(!incremental.enabled)
        #expect(incremental.mode == .incremental)
        #expect(incremental.convertHeic2Jpg)
        #expect(incremental.includes(Asset(id: "1", keywords: ["trip"])))
        #expect(!incremental.includes(Asset(id: "2", keywords: ["trip", "private"])))
        #expect(!incremental.includes(Asset(id: "3", keywords: ["other"])))
    }

    @Test func snapshotDeletesFlatPathByDefault() throws {
        let config = try Config.parse("plans:\n  - type: SnapshotFileSystemExport\n    targetFolder: /t\n")
        #expect(config.plans[0].mode == .snapshot(deleteFlatPath: true))
        #expect(config.plans[0].name == "#1")
    }

    @Test func invalidPlans() {
        #expect(throws: ConfigError.self) { try Config.parse("plans:\n  - name: no type\n") }
        #expect(throws: ConfigError.self) { try Config.parse("plans:\n  - type: Unknown\n") }
        #expect(throws: ConfigError.self) { try Config.parse("plans: [unclosed\n") }
        #expect(throws: ConfigError.self) {
            try Config.parse("plans:\n  - type: IncrementalFileSystemExport\n").plans[0].job()
        }
    }

    @Test func jobCarriesPlanSettings() throws {
        let plan = try Config.parse("""
        plans:
          - type: IncrementalFileSystemExport
            targetFolder: /t
            baseExportPath: /b
            exportDerived: false
            convertHeic2Jpg: true
        """).plans[0]
        let job = try plan.job()
        #expect(job.targetPath == "/t")
        #expect(job.baseExportPath == "/b")
        #expect(job.versions == [.originals, .current])
        #expect(job.convertHeicToJpeg)
        #expect(job.mode.name == "incremental")
    }
}

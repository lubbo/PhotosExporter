import Foundation
import SQLite3
import Testing
@testable import PhotosExporterCore

/// Builds a schema-only Photos.sqlite subset (DDL as in macOS 26 Photos) with configurable Core Data entity IDs.
private func makeDatabase(attributesEntity: Int, keywordEntity: Int, extra: String = "") throws -> String {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("photos-\(UUID().uuidString).sqlite").path
    let a = attributesEntity, k = keywordEntity
    let sql = """
        CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER);
        INSERT INTO Z_PRIMARYKEY VALUES (\(a), 'AdditionalAssetAttributes', 0, 0), (3, 'Asset', 0, 0), (\(k), 'Keyword', 0, 0);
        CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZADDITIONALATTRIBUTES INTEGER, ZDIRECTORY VARCHAR, ZFILENAME VARCHAR, ZUUID VARCHAR);
        CREATE TABLE ZADDITIONALASSETATTRIBUTES (Z_PK INTEGER PRIMARY KEY, ZASSET INTEGER, ZTITLE VARCHAR);
        CREATE TABLE ZKEYWORD (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZSHORTCUT VARCHAR, ZTITLE VARCHAR, ZUUID VARCHAR);
        CREATE TABLE Z_\(a)KEYWORDS (Z_\(a)ASSETATTRIBUTES INTEGER, Z_\(k)KEYWORDS INTEGER, PRIMARY KEY (Z_\(a)ASSETATTRIBUTES, Z_\(k)KEYWORDS));
        INSERT INTO ZASSET VALUES (1, 11, 'E', 'A1.jpeg', 'A1'), (2, 12, '6', 'A2.heic', 'A2');
        INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (11, 1, 'Sunset'), (12, 2, '');
        INSERT INTO ZKEYWORD (Z_PK, ZTITLE) VALUES (100, 'export-no-date'), (101, 'family');
        INSERT INTO Z_\(a)KEYWORDS VALUES (11, 100), (11, 101), (12, 101);
        \(extra)
        """
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw PhotosDatabaseError.open(path: path, message: "test") }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw PhotosDatabaseError.prepare(sql: sql, message: String(cString: sqlite3_errmsg(db)))
    }
    return path
}

struct PhotosDatabaseTests {
    @Test(arguments: [(1, 52), (1, 47), (1, 41), (2, 40)])
    func readsKeywordsForAnyEntityIDs(attributes: Int, keyword: Int) throws {
        let db = try PhotosDatabase(databasePath: makeDatabase(attributesEntity: attributes, keywordEntity: keyword))
        let keywords = try db.readKeywords()
        #expect(keywords["A1"]?.sorted() == ["export-no-date", "family"])
        #expect(keywords["A2"] == ["family"])
    }

    @Test func readsTitlesAndPaths() throws {
        let db = try PhotosDatabase(databasePath: makeDatabase(attributesEntity: 1, keywordEntity: 52))
        #expect(try db.readTitles() == ["A1": "Sunset"])
        #expect(try db.readOriginalFilePaths() == ["A1": "E/A1.jpeg", "A2": "6/A2.heic"])
    }

    @Test func missingKeywordColumnIsASchemaError() throws {
        let path = try makeDatabase(attributesEntity: 1, keywordEntity: 52,
                                    extra: "UPDATE Z_PRIMARYKEY SET Z_ENT = 99 WHERE Z_NAME = 'Keyword';")
        let db = try PhotosDatabase(databasePath: path)
        #expect {
            try db.readKeywords()
        } throws: { error in
            guard case PhotosDatabaseError.schema(let message) = error else { return false }
            return message.contains("Z_99KEYWORDS")
        }
    }

    @Test func missingEntityIsASchemaError() throws {
        let path = try makeDatabase(attributesEntity: 1, keywordEntity: 52,
                                    extra: "DELETE FROM Z_PRIMARYKEY WHERE Z_NAME = 'Keyword';")
        let db = try PhotosDatabase(databasePath: path)
        #expect(throws: PhotosDatabaseError.self) { try db.readKeywords() }
    }

}

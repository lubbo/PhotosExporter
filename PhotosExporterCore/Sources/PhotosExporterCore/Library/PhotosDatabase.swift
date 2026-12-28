import Foundation
import SQLite3

public enum PhotosDatabaseError: Error, CustomStringConvertible {
    case open(path: String, message: String)
    case prepare(sql: String, message: String)
    case schema(String)

    public var description: String {
        switch self {
        case .open(let path, let message): return "Cannot open \(path): \(message)"
        case .prepare(let sql, let message): return "Cannot prepare SQL (\(message)): \(sql)"
        case .schema(let message): return "Unsupported Photos.sqlite schema: \(message)"
        }
    }
}

/// Read-only access to the Photos Core Data store, for the data PhotoKit doesn't expose.
///
/// Core Data names many-to-many join tables and columns after entity IDs (e.g. `Z_1KEYWORDS.Z_52KEYWORDS`),
/// and those IDs change between Photos versions. They are resolved from `Z_PRIMARYKEY` at runtime.
public final class PhotosDatabase {
    private var db: OpaquePointer?

    public convenience init(libraryPath: String) throws {
        try self.init(databasePath: libraryPath + "/database/Photos.sqlite")
    }

    public init(databasePath: String) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            sqlite3_close(handle)
            throw PhotosDatabaseError.open(path: databasePath, message: message)
        }
        db = handle
    }

    deinit {
        sqlite3_close(db)
    }

    /// [ZUUID: title], only non-empty titles.
    public func readTitles() throws -> [String: String] {
        var result: [String: String] = [:]
        try query("""
            SELECT ZASSET.ZUUID, ZADDITIONALASSETATTRIBUTES.ZTITLE
            FROM ZASSET
            JOIN ZADDITIONALASSETATTRIBUTES ON ZASSET.ZADDITIONALATTRIBUTES = ZADDITIONALASSETATTRIBUTES.Z_PK
            WHERE ZADDITIONALASSETATTRIBUTES.ZTITLE IS NOT NULL AND ZADDITIONALASSETATTRIBUTES.ZTITLE <> ''
            """) { row in
            if let id = row.text(0), let title = row.text(1) {
                result[id] = title
            }
        }
        return result
    }

    /// [ZUUID: "ZDIRECTORY/ZFILENAME"] relative to the library's `originals` folder.
    public func readOriginalFilePaths() throws -> [String: String] {
        var result: [String: String] = [:]
        try query("SELECT ZUUID, ZDIRECTORY || '/' || ZFILENAME FROM ZASSET") { row in
            if let id = row.text(0), let path = row.text(1) {
                result[id] = path
            }
        }
        return result
    }

    /// [ZUUID: [keyword]], keywords in join-table order.
    public func readKeywords() throws -> [String: [String]] {
        let join = try keywordJoin()
        var result: [String: [String]] = [:]
        try query("""
            SELECT ZASSET.ZUUID, ZKEYWORD.ZTITLE
            FROM \(join.table)
            JOIN ZKEYWORD ON ZKEYWORD.Z_PK = \(join.table).\(join.keywordColumn)
            JOIN ZADDITIONALASSETATTRIBUTES ON ZADDITIONALASSETATTRIBUTES.Z_PK = \(join.table).\(join.attributesColumn)
            JOIN ZASSET ON ZASSET.ZADDITIONALATTRIBUTES = ZADDITIONALASSETATTRIBUTES.Z_PK
            """) { row in
            if let id = row.text(0), let keyword = row.text(1) {
                result[id, default: []].append(keyword)
            }
        }
        return result
    }

    struct KeywordJoin: Equatable {
        var table: String
        var attributesColumn: String
        var keywordColumn: String
    }

    func keywordJoin() throws -> KeywordJoin {
        let entities = try entityIDs(["AdditionalAssetAttributes", "Keyword"])
        guard let attributes = entities["AdditionalAssetAttributes"], let keyword = entities["Keyword"] else {
            throw PhotosDatabaseError.schema(
                "Z_PRIMARYKEY has no entity 'AdditionalAssetAttributes' and/or 'Keyword' (found: \(entities))")
        }
        let join = KeywordJoin(
            table: "Z_\(attributes)KEYWORDS",
            attributesColumn: "Z_\(attributes)ASSETATTRIBUTES",
            keywordColumn: "Z_\(keyword)KEYWORDS")

        let columns = try columnNames(of: join.table)
        guard !columns.isEmpty else {
            throw PhotosDatabaseError.schema("keyword join table \(join.table) not found")
        }
        let missing = [join.attributesColumn, join.keywordColumn].filter { !columns.contains($0) }
        guard missing.isEmpty else {
            throw PhotosDatabaseError.schema(
                "\(join.table) lacks column(s) \(missing.joined(separator: ", ")); has \(columns.sorted().joined(separator: ", "))")
        }
        return join
    }

    private func entityIDs(_ names: [String]) throws -> [String: Int] {
        var result: [String: Int] = [:]
        let list = names.map { "'\($0)'" }.joined(separator: ",")
        try query("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME IN (\(list))") { row in
            if let name = row.text(0) {
                result[name] = row.int(1)
            }
        }
        return result
    }

    private func columnNames(of table: String) throws -> Set<String> {
        var result = Set<String>()
        try query("PRAGMA table_info(\(table))") { row in
            if let name = row.text(1) {
                result.insert(name.uppercased())
            }
        }
        return result
    }

    struct Row {
        let stmt: OpaquePointer

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }
        }

        func int(_ column: Int32) -> Int {
            Int(sqlite3_column_int64(stmt, column))
        }
    }

    private func query(_ sql: String, _ body: (Row) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw PhotosDatabaseError.prepare(sql: sql, message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let row = Row(stmt: stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try body(row)
            } else if rc == SQLITE_DONE {
                return
            } else {
                throw PhotosDatabaseError.prepare(sql: sql, message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}

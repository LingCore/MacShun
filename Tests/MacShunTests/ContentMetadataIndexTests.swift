// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import MacShun

struct ContentMetadataIndexTests {
    private func database() throws -> SQLiteDatabase {
        let db = try #require(SQLiteDatabase(path: ":memory:"))
        try #require(db.execute("""
            CREATE TABLE docs (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE,
                               mtime REAL NOT NULL, size INTEGER NOT NULL, text BLOB);
            CREATE TEMP TABLE path_aliases (id INTEGER PRIMARY KEY, key TEXT NOT NULL);
            CREATE TEMP VIEW doc_keys AS SELECT path AS key, id FROM docs UNION ALL SELECT key, id FROM path_aliases;
            INSERT INTO docs VALUES (1, '/file', 2.75, 50, zeroblob(1024)), (2, '/original', 3.5, 60, NULL);
            INSERT INTO path_aliases VALUES (2, '/alias');
            """))
        return db
    }

    @Test func optionalIndexPreservesVersionsAndAliasesThroughUpdatesAndDeletes() throws {
        let db = try database()
        var index = ContentMetadataIndex(database: db)
        func lookup() throws -> [String: [Double]] {
            let prepared = index.lookup(2, in: db)
            let query = try #require(prepared)
            query.bind(1, "/file")
            query.bind(2, "/alias")
            var result: [String: [Double]] = [:]
            while try query.next() {
                result[query.string(4)] = [query.double(0), query.double(1), query.double(2), query.double(3)]
            }
            return result
        }
        let expected = try lookup()
        #expect(expected == ["/file": [1, 2.75, 50, 1], "/alias": [2, 3.5, 60, 0]])
        index.noteScan(65_535, searchable: 200_000, database: db, available: 1 << 30) { false }
        #expect(!index.ready)
        index.noteScan(1, searchable: 200_000, database: db, available: 1 << 30) { false }
        #expect(index.ready)
        #expect(try lookup() == expected)
        try #require(db.execute("DELETE FROM docs WHERE id=1; UPDATE docs SET size=9, mtime=4.125, text=x'01' WHERE id=2"))
        index = ContentMetadataIndex(database: db)
        #expect(index.ready)
        #expect(try lookup() == ["/alias": [2, 4.125, 9, 1]])
        try #require(db.execute("DROP INDEX docs_metadata"))
        #expect(try lookup() == ["/alias": [2, 4.125, 9, 1]])
        #expect(!index.ready)
    }

    @Test func smallOrSpaceConstrainedDatabasesSkipMaintenance() throws {
        let db = try database()
        for (searchable, free) in [(99_999, Int64(1 << 30)), (200_000, 20 << 20), (10_000_000, 600 << 20)] {
            var index = ContentMetadataIndex(database: db)
            index.noteScan(2_000_000, searchable: searchable, database: db, available: free) { false }
            #expect(!index.ready)
        }
        try #require(db.execute("INSERT INTO docs VALUES (8000000000, '/historical', 1, 10, NULL)"))
        var sparse = ContentMetadataIndex(database: db)
        sparse.noteScan(100_000, searchable: 100_000, database: db, available: 1 << 30) { false }
        #expect(!ContentMetadataIndex(database: db).ready)
    }

    @Test func successfulMaintenanceReclaimsWALWithoutWaitingForReaders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("sample.sqlite").path
        let db = try #require(SQLiteDatabase(path: path))
        try #require(db.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE docs (id INTEGER PRIMARY KEY, mtime REAL, size INTEGER, text BLOB);
            WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<6000)
            INSERT INTO docs SELECT i, 2.5, 3, NULL FROM ids
            """))
        func walSize() throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: path + "-wal")
            return try #require(attributes[.size] as? NSNumber).intValue
        }
        #expect(try walSize() > 0)
        var index = ContentMetadataIndex(database: db)
        index.noteScan(100_000, searchable: 100_000, database: db, available: 1 << 30) { false }
        #expect(index.ready)
        #expect(try walSize() == 0)
        #expect(db.int("PRAGMA busy_timeout") == 2000)
        try #require(db.execute("DROP INDEX docs_metadata"))
        let reader = try #require(SQLiteDatabase(path: path, create: false))
        try #require(reader.execute("BEGIN"))
        #expect(reader.int("SELECT count(*) FROM docs") == 6000)
        index = ContentMetadataIndex(database: db)
        index.noteScan(100_000, searchable: 100_000, database: db, available: 1 << 30) { false }
        #expect(index.ready)
        #expect(db.int("PRAGMA busy_timeout") == 2000)
        #expect(try walSize() > 0)
        #expect(reader.int("SELECT count(*) FROM docs") == 6000)
        try #require(reader.execute("ROLLBACK"))
        #expect(ContentMetadataIndex(database: reader).ready)
    }

    @Test func cancelledIndexBuildRollsBackAndReleasesProgressCallback() throws {
        let db = try database()
        try #require(db.execute("""
            WITH RECURSIVE ids(i) AS (VALUES(3) UNION ALL SELECT i+1 FROM ids WHERE i<6000)
            INSERT INTO docs(id,path,mtime,size) SELECT i, '/test/' || i, 2.5, 3 FROM ids
            """))
        var index = ContentMetadataIndex(database: db)
        var calls = 0
        index.noteScan(100_000, searchable: 100_000, database: db, available: 1 << 30) {
            calls += 1
            return calls > 1
        }
        #expect(calls > 1)
        #expect(!ContentMetadataIndex(database: db).ready)
        let interrupted = calls
        try #require(db.execute("UPDATE docs SET size=size+1"))
        index.noteScan(100_000, searchable: 100_000, database: db, available: 1 << 30) { false }
        #expect(!index.ready)
        #expect(db.int("SELECT count(*) FROM docs WHERE size=4") == 5998)
        #expect(calls == interrupted)
        #expect(db.int("SELECT count(*) FROM pragma_integrity_check WHERE integrity_check = 'ok'") == 1)
    }
}

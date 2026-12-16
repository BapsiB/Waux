import Foundation
import SQLite3
import Testing
@testable import VAUX

struct CollectionUpgradeTests {
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let db: OpaquePointer
        var file: URL { directory.appendingPathComponent("Synthetic collection.vaux") }
        var upgrade: CollectionUpgrade { CollectionUpgrade(db: db, rootPath: "/Music/Test") }
        var definition: CollectionDefinition {
            CollectionDefinition(id: "fixture", name: "Synthetic", type: .local, dbPath: file.path)
        }

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            var connection: OpaquePointer?
            guard sqlite3_open(directory.appendingPathComponent("Synthetic collection.vaux").path, &connection) == SQLITE_OK,
                  let connection else { throw CollectionError.databaseNotOpen }
            db = connection
        }

        deinit {
            sqlite3_close(db)
            try? FileManager.default.removeItem(at: directory)
        }

        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw CollectionError.queryFailed(message: String(cString: sqlite3_errmsg(db)))
            }
        }

        func values(_ sql: String, on connection: OpaquePointer? = nil) throws -> [String] {
            let handle = connection ?? db
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw CollectionError.queryFailed(message: "\(sql) failed with \(String(cString: sqlite3_errmsg(handle)))")
            }
            var result: [String] = []
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                result.append(sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "NULL")
                status = sqlite3_step(stmt)
            }
            guard status == SQLITE_DONE else { throw CollectionError.invalidData }
            return result
        }

        func legacy() throws {
            try execute("""
                CREATE TABLE music(id INTEGER PRIMARY KEY, path TEXT, waveformData TEXT);
                CREATE TABLE playlists(id TEXT PRIMARY KEY, name TEXT NOT NULL);
                CREATE TABLE playlist_tracks(playlist_id TEXT, track_path TEXT, sort_order INTEGER);
                INSERT INTO music VALUES (1,'A/one.wav','[0.5, 1]'), (2,'B/loop.wav','[]'),
                    (3,'C/loop.wav',NULL), (4,'D/end.wav','[invalid]');
                INSERT INTO playlists VALUES ('mylist','Fixture');
                INSERT INTO playlist_tracks VALUES ('mylist','A/one.wav',0),('mylist','/Music/Test/A/one.wav',1),
                    ('mylist','old/loop.wav',2),('mylist','missing.wav',3),('mylist','D/end.wav',4);
                """)
        }
    }

    @Test func fiveEntryPlaylistAndFullRecoveryCopy() throws {
        let f = try Fixture()
        try f.execute("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0")
        try f.legacy()
        let report = try f.upgrade.run()
        #expect(report.unresolvedEntries == 2)
        #expect(report.invalidWaveforms == 1)
        #expect(report.notice?.contains("2 playlist entries") == true)
        #expect(report.notice?.contains("old/loop.wav") == true)
        #expect(try f.values("SELECT track_id || '@' || sort_order FROM playlist_tracks ORDER BY sort_order, rowid") == ["1@0", "1@1", "4@4"])
        #expect(try f.values("SELECT track_path || ':' || reason FROM playlist_upgrade_issues ORDER BY sort_order") ==
            ["old/loop.wav:ambiguous path", "missing.wav:missing path"])
        #expect(try f.values("SELECT count(*) FROM playlist_tracks_legacy") == ["5"])
        #expect(try f.values("SELECT bin_count || ':' || length(bins) FROM waveforms ORDER BY track_id") == ["256:1024", "0:0"])
        #expect(try f.values("SELECT waveformData FROM music ORDER BY id") == ["NULL", "NULL", "NULL", "[invalid]"])
        #expect(try f.values("PRAGMA foreign_key_check").isEmpty)

        let url = try #require(report.backup)
        var backup: OpaquePointer?
        defer { sqlite3_close(backup) }
        try #require(sqlite3_open_v2(url.path, &backup, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        #expect(try f.values("PRAGMA integrity_check", on: backup) == ["ok"])
        #expect(try f.values("SELECT track_path FROM playlist_tracks ORDER BY sort_order", on: backup) ==
            ["A/one.wav", "/Music/Test/A/one.wav", "old/loop.wav", "missing.wav", "D/end.wav"])
        #expect(try f.values("SELECT waveformData FROM music ORDER BY id", on: backup) == ["[0.5, 1]", "[]", "NULL", "[invalid]"])
        try f.execute("DELETE FROM waveforms")
        #expect(try f.upgrade.run().backup == nil)
        #expect(try f.values("SELECT count(*) FROM waveforms") == ["0"])
        #expect(try f.values("SELECT count(*) FROM playlist_tracks") == ["3"])
    }

    @Test func ambiguousAliasesOrphansAndStableTies() throws {
        let f = try Fixture()
        try f.legacy()
        try f.execute("""
            INSERT INTO music VALUES (5,'A/./one.wav',NULL),(6,'D/dup.wav',NULL),(7,'D/dup.wav',NULL);
            INSERT INTO playlist_tracks VALUES ('mylist','D/dup.wav',5),('gone','D/end.wav',0),
                ('mylist','C/loop.wav',4),('mylist','/Music/Test/B/loop.wav',4),
                ('mylist','D/end.wav',4),('mylist','other/end.wav',6);
            """)
        let report = try f.upgrade.run()
        #expect(report.unresolvedEntries == 7)
        #expect(try f.values("SELECT track_id FROM playlist_tracks ORDER BY sort_order, rowid") == ["4", "3", "2", "4"])
        #expect(try f.values("SELECT reason FROM playlist_upgrade_issues WHERE playlist_id='gone'") == ["missing playlist"])
        #expect(try f.values("SELECT reason FROM playlist_upgrade_issues WHERE track_path='other/end.wav'") == ["missing path"])
        try f.execute("DELETE FROM music WHERE id = 4")
        #expect(try f.values("SELECT count(*) FROM playlist_tracks") == ["2"])
        #expect(try f.values("SELECT count(*) FROM playlist_tracks_legacy") == ["11"])
    }

    @Test func rollbackAfterPlaylistAndWaveformWritesThenRetry() throws {
        let f = try Fixture()
        try f.legacy()
        try f.execute("""
            CREATE TRIGGER stop_upgrade BEFORE UPDATE OF waveformData ON music
            BEGIN SELECT RAISE(ABORT, 'simulated failure'); END;
            """)
        #expect(throws: (any Error).self) { try f.upgrade.run() }
        #expect(sqlite3_get_autocommit(f.db) == 1)
        #expect(try f.values("SELECT count(track_path) FROM playlist_tracks") == ["5"])
        #expect(try f.values("SELECT waveformData FROM music WHERE id=1") == ["[0.5, 1]"])
        #expect(try f.values("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name") == ["music", "playlist_tracks", "playlists"])
        #expect(try !f.upgrade.columns("music").contains("dateAdded"))
        try f.execute("DROP TRIGGER stop_upgrade")
        #expect(try f.upgrade.run().unresolvedEntries == 2)
        #expect(try f.upgrade.run().backup == nil)
        #expect(try f.values("SELECT count(*) FROM waveforms") == ["2"])
        #expect(try f.values("SELECT count(*) FROM playlist_tracks") == ["3"])
    }

    @Test func existingBinaryAndInvalidJSONSurviveRetry() throws {
        let f = try Fixture()
        try f.legacy()
        try f.execute("""
            \(CollectionUpgrade.waveformsSQL);
            INSERT INTO waveforms VALUES (1, X'0000803F', 1, 1);
            INSERT INTO music VALUES (5, 'E/overflow.wav', '[1e100]'),(6,'F/null.wav','null');
            """)
        #expect(try f.upgrade.run().invalidWaveforms == 3)
        #expect(try f.values("SELECT hex(bins) FROM waveforms WHERE track_id=1") == ["0000803F"])
        #expect(try f.values("SELECT waveformData FROM music WHERE id=1") == ["[0.5, 1]"])
        try f.execute("DELETE FROM waveforms")
        #expect(try f.upgrade.run().notice == nil)
        #expect(try f.values("SELECT count(*) FROM waveforms") == ["0"])
    }

    @Test func readOnlyAndIncompatibleSchemasFailClosed() throws {
        let f = try Fixture()
        try f.legacy()
        var reader: OpaquePointer?
        defer { sqlite3_close(reader) }
        try #require(sqlite3_open_v2(f.file.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        let readOnly = CollectionUpgrade(db: try #require(reader), rootPath: nil)
        #expect(throws: (any Error).self) { try readOnly.run() }
        try f.execute("ALTER TABLE playlist_tracks ADD COLUMN track_id INTEGER")
        #expect(throws: (any Error).self) { try f.upgrade.run() }
        #expect(try f.values("SELECT count(track_path) FROM playlist_tracks") == ["5"])
    }

    @Test func rejectedCommitRestoresBothFormats() throws {
        let f = try Fixture()
        try f.legacy()
        sqlite3_commit_hook(f.db, { _ in 1 }, nil)
        #expect(throws: (any Error).self) { try f.upgrade.run() }
        sqlite3_commit_hook(f.db, nil, nil)
        #expect(sqlite3_get_autocommit(f.db) == 1)
        #expect(try f.values("SELECT count(track_path) FROM playlist_tracks") == ["5"])
        #expect(try f.values("SELECT count(waveformData) FROM music") == ["3"])
        #expect(try f.upgrade.columns("waveforms").isEmpty)
        #expect(try f.upgrade.run().unresolvedEntries == 2)
    }

    @Test func conflictingArchiveCannotBeOverwritten() throws {
        let f = try Fixture()
        try f.legacy()
        try f.execute("CREATE TABLE playlist_tracks_legacy AS SELECT 'keep me' AS data")
        #expect(throws: (any Error).self) { try f.upgrade.run() }
        #expect(try f.values("SELECT data FROM playlist_tracks_legacy") == ["keep me"])
        #expect(try f.values("SELECT count(track_path) FROM playlist_tracks") == ["5"])
        #expect(try f.upgrade.columns("waveforms").isEmpty)
    }

    @Test func existingIDDatabaseDoesNotGetRewritten() throws {
        let f = try Fixture()
        try f.execute("""
            CREATE TABLE music(id INTEGER PRIMARY KEY, path TEXT, waveformData TEXT);
            CREATE TABLE playlists(id TEXT PRIMARY KEY, name TEXT NOT NULL);
            CREATE TABLE playlist_tracks(playlist_id TEXT, track_id INTEGER, sort_order INTEGER,
                PRIMARY KEY(playlist_id,track_id));
            INSERT INTO music VALUES(7,'x.wav',NULL);
            INSERT INTO playlists VALUES('p','Current');
            INSERT INTO playlist_tracks VALUES('p',7,9);
            \(CollectionUpgrade.waveformsSQL);
            INSERT INTO waveforms VALUES(7,X'0000803F',1,1);
            """)
        #expect(try f.upgrade.run().backup == nil)
        #expect(try f.values("SELECT track_id || '@' || sort_order FROM playlist_tracks") == ["7@9"])
        #expect(try f.values("SELECT hex(bins) FROM waveforms") == ["0000803F"])
    }

    @Test @MainActor func collectionOpenAndReloadWithRealServices() async throws {
        let f = try Fixture()
        let service = CollectionService()
        try service.createNewLocalDatabase(at: f.file.path)
        let samples = "[0.25," + String(repeating: "0,", count: 1022) + "0.75]"
        try f.execute("""
            ALTER TABLE music ADD COLUMN waveformData TEXT;
            DROP TABLE playlist_tracks;
            CREATE TABLE playlist_tracks(playlist_id TEXT, track_path TEXT, sort_order INTEGER);
            INSERT INTO music(id,title,path,isUrl,waveformData,rating,comment)
                VALUES (4294967297,'Title','https://fixture.invalid/a',1,'\(samples)',3,'Comment'),
                       (2,'Empty','https://fixture.invalid/b',1,'[]',0,''),
                       (3,'Missing','https://fixture.invalid/c',1,NULL,0,'');
            INSERT INTO playlists(id,name) VALUES ('p','Fixture');
            INSERT INTO playlist_tracks VALUES ('p','https://fixture.invalid/a',1),
                ('p','https://fixture.invalid/missing',2), ('p','https://fixture.invalid/a',3);
            CREATE TRIGGER stop_upgrade BEFORE INSERT ON waveforms
                BEGIN SELECT RAISE(FAIL, 'test insert failure'); END;
            """)
        do {
            try await service.openCollection(f.definition)
            Issue.record("Expected an insert failure")
        } catch {
            #expect(error.localizedDescription.contains("test insert failure"))
        }
        #expect(service.getDatabase() == nil)
        #expect(!service.isLoading)
        #expect(service.upgradeNotice == nil)
        try f.execute("DROP TRIGGER stop_upgrade")
        try await service.openCollection(f.definition)
        defer { service.closeCollection() }
        #expect(service.upgradeNotice != nil)
        let playlists = PlaylistService()
        playlists.setDatabase(service.getDatabase(), collectionDefinition: f.definition,
                              databaseQueue: service.databaseQueue, collectionService: service)
        try await playlists.loadPlaylists()
        let ordered = try #require(playlists.playlists.first?.trackIds)
        #expect(ordered == [4294967297, 4294967297])
        try await service.loadAllTracks()
        #expect(service.tracks(ids: ordered).map(\.title) == ["Title", "Title"])
        #expect(service.track(id: 4294967297)?.rating == 3)
        #expect(service.track(id: 4294967297)?.comment == "Comment")
        #expect(service.track(id: 4294967297)?.waveformStatus == .ready)
        #expect(service.track(id: 2)?.waveformStatus == .empty)
        #expect(service.track(id: 3)?.waveformStatus == .missing)
        let bins = await service.loadWaveformBins(ids: [4294967297, 2, 3])
        #expect(bins[4294967297]?.count == 256)
        #expect(bins[4294967297]?.first == 0.25)
        #expect(bins[4294967297]?.last == 0.75)
        #expect(bins[2] == [])
        #expect(bins[3] == nil)
        playlists.closeCollection()
        try await service.openCollection(f.definition)
        #expect(service.upgradeNotice == nil)
    }

    @Test func freshDatabaseAndPlaylistServiceRoundTrip() async throws {
        let f = try Fixture()
        #expect(try f.upgrade.run(createIfEmpty: true).backup == nil)
        try f.execute("""
            INSERT INTO music(id,title,path) VALUES (1,'One','one'),(2,'Two','two'),(3,'Three','three');
            INSERT INTO playlists(id,name) VALUES ('p','Playlist');
            INSERT INTO playlist_tracks(playlist_id,track_id,sort_order) VALUES ('p',2,80),('p',1,80),('p',2,80);
            """)
        let collection = CollectionService()
        let playlists = PlaylistService()
        playlists.setDatabase(f.db, collectionDefinition: f.definition, databaseQueue: collection.databaseQueue, collectionService: collection)
        try await playlists.loadPlaylists()
        #expect(playlists.playlists.first?.trackIds == [2,1,2])
        let result = try await playlists.addTracksToPlaylist(playlistId: "p", trackIds: [1,3,3])
        #expect(result.newTracks == 1 && result.duplicateTracks == 2)
        let copy = try await playlists.duplicatePlaylist(playlistId: "p", newName: "Copy")
        #expect(copy.trackIds == [2,1,2,3])
        try await playlists.loadPlaylists()
        #expect(playlists.playlists.allSatisfy { $0.trackIds == [2,1,2,3] })
        playlists.closeCollection()
    }
}

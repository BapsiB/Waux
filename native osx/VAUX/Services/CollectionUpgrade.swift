import Foundation
import SQLite3

/// Runs on a private connection before any reader, writer or automatic backup
/// can observe the new schema. New collections use the same schema as upgrades.
struct CollectionUpgrade {
    struct Report {
        var backup: URL?
        var unresolvedEntries = 0
        var invalidWaveforms = 0
        var examples: [String] = []

        var notice: String? {
            guard let backup else { return nil }
            var lines = ["VAUX saved the original database next to your collection as \(backup.lastPathComponent). Use that copy with older versions of VAUX."]
            if unresolvedEntries > 0 {
                let noun = unresolvedEntries == 1 ? "playlist entry" : "playlist entries"
                lines.append("\(unresolvedEntries) \(noun) could not be matched safely. VAUX saved the original paths, positions and reasons in playlist_upgrade_issues.")
                lines.append(examples.joined(separator: "\n"))
            }
            if invalidWaveforms > 0 {
                let noun = invalidWaveforms == 1 ? "unreadable waveform" : "unreadable waveforms"
                lines.append("VAUX kept \(invalidWaveforms) \(noun) in music.waveformData for recovery. It can regenerate waveforms from the audio files.")
            }
            return lines.joined(separator: "\n\n")
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = "Collection upgrade failed. " + message }
    }

    let db: OpaquePointer
    let rootPath: String?

    private var path: String { String(cString: sqlite3_db_filename(db, "main")) }
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func run(createIfEmpty: Bool = false) throws -> Report {
        try execute("PRAGMA foreign_keys = ON")
        guard try integer("PRAGMA foreign_keys") == 1 else { throw Failure("Foreign keys are disabled.") }
        let binaryFields: Set<String> = ["track_id", "bins", "bin_count", "version"]
        if sqlite3_db_readonly(db, "main") == 1 {
            let membership = try columns("playlist_tracks")
            guard membership.contains("track_id"), !membership.contains("track_path"),
                  try columns("waveforms").isSuperset(of: binaryFields),
                  try columns("playlists").contains("folder_id") else {
                throw Failure("Open a writable copy to upgrade this read-only collection.")
            }
            return Report()
        }

        var report = Report()
        try execute("BEGIN IMMEDIATE")
        do {
            let music = try columns("music")
            let membership = try columns("playlist_tracks")
            let legacyPaths = membership.contains("track_path")
            guard membership.isEmpty || (legacyPaths != membership.contains("track_id") &&
                membership.isSuperset(of: ["playlist_id", "sort_order"])) else {
                throw Failure("Unrecognized playlist membership schema.")
            }
            guard !music.isEmpty || (createIfEmpty && membership.isEmpty) else {
                throw Failure("Missing music table.")
            }

            let binary = try columns("waveforms")
            guard binary.isEmpty || binary.isSuperset(of: binaryFields) else {
                throw Failure("Unrecognized waveform schema.")
            }

            let legacyJSON = try music.contains("waveformData")
                && columns("waveform_upgrade_issues").isEmpty
                && integer("SELECT EXISTS(SELECT 1 FROM music WHERE waveformData IS NOT NULL)") == 1
            if legacyPaths || legacyJSON {
                report.backup = try backupOriginal()
            }
            try prepareSchema(music: music)
            if legacyPaths {
                try migratePlaylists(report: &report)
            } else {
                try execute(Self.playlistSQL)
            }
            try execute("""
                CREATE INDEX IF NOT EXISTS idx_playlist_order ON playlist_tracks(playlist_id, sort_order);
                CREATE INDEX IF NOT EXISTS idx_playlist_music ON playlist_tracks(track_id, playlist_id);
                """)
            if legacyJSON {
                report.invalidWaveforms = try migrateWaveforms()
            }
            try execute("COMMIT")
            return report
        } catch {
            if sqlite3_get_autocommit(db) == 0 {
                try execute("ROLLBACK")
                // A clean rollback leaves the original intact. Don't fill the
                // volume with repeated snapshots if the same upgrade fails.
                if let backup = report.backup { try? FileManager.default.removeItem(at: backup) }
            }
            throw error
        }
    }

    // The automatic backups omit samples and rotate. This independent copy must
    // include everything, even uncheckpointed WAL pages, and never be overwritten.
    private func backupOriginal() throws -> URL {
        guard !path.isEmpty else { throw Failure("A file-backed collection is required for a recovery copy.") }
        let original = URL(fileURLWithPath: path)
        let url = original.appendingPathExtension("pre-upgrade-\(UUID().uuidString).sqlite")
        // The writer holds BEGIN IMMEDIATE. Use a second reader because the
        // SQLite backup API cannot copy from an active writing connection.
        var source: OpaquePointer?
        var destination: OpaquePointer?
        try Data().write(to: url, options: .withoutOverwriting)
        var complete = false
        defer {
            sqlite3_close(source)
            sqlite3_close(destination)
            if !complete { try? FileManager.default.removeItem(at: url) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard sqlite3_open_v2(path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(url.path, &destination, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let target = destination,
              let copy = sqlite3_backup_init(target, "main", source, "main") else {
            throw Failure("Could not start the recovery copy next to the collection.")
        }
        let result = sqlite3_backup_step(copy, -1)
        let finish = sqlite3_backup_finish(copy)
        guard result == SQLITE_DONE, finish == SQLITE_OK else {
            throw Failure("Could not save the recovery copy (SQLite \(result), \(finish)). Check available space.")
        }
        // A copy of a WAL database inherits its journal mode. Make it
        // standalone so even a read-only recovery tool can open it.
        let snapshot = CollectionUpgrade(db: target, rootPath: nil)
        try snapshot.execute("PRAGMA journal_mode = DELETE")
        var verified = false
        try snapshot.rows("PRAGMA quick_check") { row in
            guard text(row, 0) == "ok" else { throw Failure("The recovery copy failed verification.") }
            verified = true
        }
        guard verified else { throw Failure("Could not verify the recovery copy.") }
        complete = true
        return url
    }

    // Each occurrence has its own identity, even with repeated IDs or tied sort
    // positions. Preserve the legacy rowid as the final ordering key.
    private static let playlistSQL = """
        CREATE TABLE IF NOT EXISTS playlist_tracks (
            entry_id INTEGER PRIMARY KEY,
            playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
            track_id INTEGER NOT NULL REFERENCES music(id) ON DELETE CASCADE,
            sort_order INTEGER NOT NULL DEFAULT 0
        )
        """

    private func migratePlaylists(report: inout Report) throws {
        var pairs: [(Int, String)] = []
        try rows("SELECT id, path FROM music") { row in
            if let path = text(row, 1) { pairs.append((Int(sqlite3_column_int64(row, 0)), path)) }
        }
        let lookup = PlaylistPathLookup(idAndPaths: pairs, collectionRootPath: rootPath, databasePath: path)
        try execute("""
            ALTER TABLE playlist_tracks RENAME TO playlist_tracks_legacy;
            CREATE TABLE playlist_upgrade_issues (
                source_rowid INTEGER PRIMARY KEY, playlist_id TEXT, track_path TEXT, sort_order INTEGER, reason TEXT NOT NULL
            );
            \(Self.playlistSQL);
            """)
        let insert = try prepare("""
            INSERT INTO playlist_tracks(entry_id, playlist_id, track_id, sort_order)
            SELECT rowid, playlist_id, ?, sort_order FROM playlist_tracks_legacy WHERE rowid = ?
            """)
        defer { sqlite3_finalize(insert) }
        let issue = try prepare("""
            INSERT INTO playlist_upgrade_issues(source_rowid, playlist_id, track_path, sort_order, reason)
            SELECT rowid, playlist_id, track_path, sort_order, ? FROM playlist_tracks_legacy WHERE rowid = ?
            """)
        defer { sqlite3_finalize(issue) }
        let label = try columns("playlists").contains("name") ? "COALESCE(p.name, l.playlist_id)" : "l.playlist_id"
        try rows("""
            SELECT l.rowid, l.track_path, p.id, l.sort_order, \(label)
            FROM playlist_tracks_legacy l LEFT JOIN playlists p ON p.id = l.playlist_id
            """) { row in
            let rowID = sqlite3_column_int64(row, 0)
            let reason: String
            if sqlite3_column_type(row, 2) == SQLITE_NULL {
                reason = "missing playlist"
            } else if sqlite3_column_type(row, 3) != SQLITE_INTEGER {
                reason = "invalid order"
            } else {
                switch lookup.match(text(row, 1) ?? "") {
                case .found(let id):
                    try check(sqlite3_bind_int64(insert, 1, Int64(id)))
                    try check(sqlite3_bind_int64(insert, 2, rowID))
                    try insertOne(insert)
                    return
                case .ambiguous: reason = "ambiguous path"
                case .missing: reason = "missing path"
                }
            }
            try check(sqlite3_bind_text(issue, 1, reason, -1, transient))
            try check(sqlite3_bind_int64(issue, 2, rowID))
            try insertOne(issue)
            report.unresolvedEntries += 1
            if report.examples.count < 3 {
                let playlist = text(row, 4) ?? "Unknown playlist"
                let path = text(row, 1) ?? "Unknown file"
                report.examples.append("\(playlist.prefix(48)) · \(path.suffix(100)) (\(reason))")
            }
        }
        guard try integer("""
            SELECT (SELECT count(*) FROM playlist_tracks_legacy) =
                   (SELECT count(*) FROM playlist_tracks) + (SELECT count(*) FROM playlist_upgrade_issues)
            """) == 1 else { throw Failure("Playlist entry counts differ.") }
    }

    static let waveformsSQL = """
        CREATE TABLE IF NOT EXISTS waveforms (
            track_id INTEGER PRIMARY KEY REFERENCES music(id) ON DELETE CASCADE,
            bins BLOB NOT NULL, bin_count INTEGER NOT NULL, version INTEGER NOT NULL
        )
        """

    private func migrateWaveforms() throws -> Int {
        // This table also marks a completed JSON pass. Retained JSON must never
        // resurrect old samples after a refresh, a clear or an automatic restore.
        try execute("""
            CREATE TABLE waveform_upgrade_issues (track_id INTEGER PRIMARY KEY, reason TEXT NOT NULL);
            INSERT INTO waveform_upgrade_issues
                SELECT m.id, 'existing binary' FROM music m JOIN waveforms w ON w.track_id = m.id
                WHERE m.waveformData IS NOT NULL;
            """)
        let insert = try prepare("INSERT INTO waveforms(track_id, bins, bin_count, version) VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(insert) }
        let invalid = try prepare("INSERT INTO waveform_upgrade_issues VALUES (?, 'invalid JSON')")
        defer { sqlite3_finalize(invalid) }
        let decoder = JSONDecoder()
        var migrated = 0
        var invalidIDs: [Int64] = []
        try rows("""
            SELECT id, waveformData FROM music WHERE waveformData IS NOT NULL
            AND id NOT IN (SELECT track_id FROM waveform_upgrade_issues)
            """) { row in
            let id = sqlite3_column_int64(row, 0)
            guard let json = text(row, 1),
                  let samples = try? decoder.decode([Double].self, from: Data(json.utf8)),
                  samples.allSatisfy({ Float($0).isFinite }) else {
                invalidIDs.append(id)
                return
            }
            let bins = WaveformCodec.downsample(samples, to: WaveformCodec.binCount)
            let blob = WaveformCodec.encode(bins)
            try check(sqlite3_bind_int64(insert, 1, id))
            if blob.isEmpty {
                try check(sqlite3_bind_zeroblob(insert, 2, 0))
            } else {
                try blob.withUnsafeBytes { bytes in
                    try check(sqlite3_bind_blob(insert, 2, bytes.baseAddress, Int32(bytes.count), transient))
                }
            }
            try check(sqlite3_bind_int(insert, 3, Int32(bins.count)))
            try check(sqlite3_bind_int(insert, 4, Int32(WaveformCodec.blobVersion)))
            try insertOne(insert)
            migrated += 1
        }
        for id in invalidIDs {
            try check(sqlite3_bind_int64(invalid, 1, id))
            try insertOne(invalid)
        }
        // Clear only converted rows, after the read cursor is finalized. The
        // complete original samples remain in the independent recovery copy.
        try execute("""
            UPDATE music SET waveformData = NULL WHERE waveformData IS NOT NULL
            AND id NOT IN (SELECT track_id FROM waveform_upgrade_issues)
            AND id IN (SELECT track_id FROM waveforms WHERE version = \(WaveformCodec.blobVersion)
                AND bin_count IN (0, \(WaveformCodec.binCount)) AND length(bins) = 4 * bin_count)
            """)
        guard sqlite3_changes(db) == migrated else { throw Failure("Waveform counts differ.") }
        return invalidIDs.count
    }

    private func prepareSchema(music: Set<String>) throws {
        if music.isEmpty {
            try execute("""
                CREATE TABLE music (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, artist TEXT, album TEXT,
                    albumArtist TEXT, composer TEXT, genre TEXT, year INTEGER, trackNumber INTEGER,
                    discNumber INTEGER, bpm INTEGER, path TEXT NOT NULL, isUrl INTEGER NOT NULL DEFAULT 0,
                    duration INTEGER, timeMarkers TEXT, rating INTEGER DEFAULT 0, comment TEXT,
                    generalTags TEXT, dateAdded TEXT DEFAULT ''
                )
                """)
        } else if !music.contains("dateAdded") {
            let date = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-86400 * 30))
            try execute("""
                ALTER TABLE music ADD COLUMN dateAdded TEXT DEFAULT '';
                UPDATE music SET dateAdded = '\(date)';
                """)
        }
        try execute("""
            CREATE TABLE IF NOT EXISTS ui_settings (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE IF NOT EXISTS local_root_folders (path TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS playlists (id TEXT PRIMARY KEY, name TEXT NOT NULL, folder_id TEXT);
            CREATE TABLE IF NOT EXISTS playlist_folders (
                id TEXT PRIMARY KEY, name TEXT NOT NULL,
                parent_folder_id TEXT REFERENCES playlist_folders(id) ON DELETE CASCADE,
                date_created TEXT NOT NULL, date_modified TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS track_groups (
                id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '',
                main_track_id INTEGER NOT NULL REFERENCES music(id) ON DELETE CASCADE,
                date_created TEXT NOT NULL, is_expanded INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS track_group_members (
                group_id TEXT NOT NULL REFERENCES track_groups(id) ON DELETE CASCADE,
                track_id INTEGER NOT NULL REFERENCES music(id) ON DELETE CASCADE,
                PRIMARY KEY (group_id, track_id)
            );
            \(Self.waveformsSQL);
            """)
        if try !columns("playlists").contains("folder_id") {
            try execute("ALTER TABLE playlists ADD COLUMN folder_id TEXT")
        }
        try execute("""
            CREATE INDEX IF NOT EXISTS idx_playlists_folder_id ON playlists(folder_id);
            CREATE INDEX IF NOT EXISTS idx_playlist_folders_parent_id ON playlist_folders(parent_folder_id);
            CREATE INDEX IF NOT EXISTS idx_playlist_folders_name ON playlist_folders(name);
            CREATE INDEX IF NOT EXISTS idx_track_groups_main_track_id ON track_groups(main_track_id);
            CREATE INDEX IF NOT EXISTS idx_track_group_members_track_id ON track_group_members(track_id);
            CREATE INDEX IF NOT EXISTS idx_track_group_members_group_id ON track_group_members(group_id);
            CREATE INDEX IF NOT EXISTS idx_track_group_members_composite ON track_group_members(group_id, track_id);
            CREATE INDEX IF NOT EXISTS idx_track_groups_name ON track_groups(name);
            CREATE INDEX IF NOT EXISTS idx_track_groups_date_created ON track_groups(date_created);
            """)
    }

    // MARK: - Checked SQLite operations

    func columns(_ table: String) throws -> Set<String> {
        var result = Set<String>()
        try rows("PRAGMA table_info(\(table))") { row in
            guard let name = text(row, 1) else { throw Failure("Invalid column name.") }
            result.insert(name)
        }
        return result
    }

    private func integer(_ sql: String) throws -> Int {
        var value: Int?
        try rows(sql) { value = Int(sqlite3_column_int64($0, 0)) }
        guard let value else { throw Failure("Expected a query result.") }
        return value
    }

    private func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(row, column) else { return nil }
        let count = Int(sqlite3_column_bytes(row, column))
        let buffer = UnsafeBufferPointer(start: bytes, count: count)
        guard !buffer.contains(0) else { return nil }
        return String(bytes: buffer, encoding: .utf8)
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Failure(String(cString: sqlite3_errmsg(db))) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw Failure("Missing SQL statement.") }
        return statement
    }

    private func rows(_ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try body(statement)
            case SQLITE_DONE: return
            default: throw Failure(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func insertOne(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw Failure("Expected one inserted row. " + String(cString: sqlite3_errmsg(db)))
        }
        try check(sqlite3_reset(statement))
    }
}

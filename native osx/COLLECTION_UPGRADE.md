# VAUX collection upgrade on macOS

## Why the storage format changes

Playlists now refer to stable music IDs. VAUX can look up an ordered list of IDs directly, and a rename can keep the same membership. Previously, loading a playlist involved repeated path searches across the library. Track queries now read metadata and a waveform status. The samples live in a separate SQLite table, so completing a waveform can update its own view without publishing the full track list.

The saved optimized Swift benchmarks used synthetic libraries on arm64 macOS. These figures are medians for individual operations on the original 0.7 checkout (`b0a4710`). They exclude real playback and disk imports.

| Operation | 10,000 tracks | 50,000 tracks |
| --- | ---: | ---: |
| Group-aware title sort | 103.5 ms | 468.8 ms |
| Search with no matches | 97.5 ms | 448.8 ms |
| Build folder tree | 88.0 ms | 448.4 ms |
| 80 metadata lookups near the end | 90.2 ms | 588.1 ms |

The 500-entry path matching and ordering fixture took 2.71 s at 10,000 tracks. The 0.8 (`2bf0ba1`) ID lookup fixture took 0.11 ms with the index already built. The separate 10,000-track offscreen table test on 0.7 took 89 ms per forced scroll step near the top and 366 ms near the bottom. Five simulated offscreen waveform completions triggered five sorts. These are baseline observations. They do not measure end-to-end responsiveness of this checkout.

## What happens on first open

- Use a writable copy and close other clients of the same collection. Allow space beside the database for a full copy, the SQLite journal and new waveform data. First open can take time on a large library.
- Before changing legacy membership or converting JSON, VAUX takes a SQLite snapshot under a writer lock. It includes committed WAL data, uses a standalone journal mode and passes SQLite's quick check before conversion. Its name looks like `collection.vaux.pre-upgrade-<UUID>.sqlite`. It stays beside the original, outside the rotating automatic backups. Automatic backups omit waveform samples.
- Schema setup, membership conversion and waveform conversion share one transaction. If a database operation fails, VAUX stops opening the collection and rolls back. Resolve the cause, such as a full disk or a locked database, then reopen. A clean rollback can remove the new snapshot because the original remains intact. A successful reopen skips completed conversions. Never delete or rename recovery tables to force a retry.
- VAUX retains the path table as `playlist_tracks_legacy`. Each safe match becomes a separate entry in `playlist_tracks`. The original sort position and source row ID preserve gaps, ties and repeated tracks. The existing display groups rows by track ID and sorts by column, so repeated occurrences may share one visible row. New additions still avoid duplicates.
- The matcher compares full paths with the collection root, local path normalization and macOS temporary directory aliases. It never guesses from a basename alone. Missing tracks, ambiguous paths, missing playlists and invalid positions stay out of active membership. The notice gives counts and examples. The complete records are in `playlist_upgrade_issues`.
- Valid JSON arrays convert to 256 Float32 bins using peak downsampling. An empty array becomes a zero-length blob. Missing values stay missing. Existing binary data takes precedence. Unreadable or conflicting JSON stays in `music.waveformData` and is listed in `waveform_upgrade_issues`. VAUX clears converted JSON only after writing the binary rows and checking counts in the transaction. The snapshot retains original resolution and precision.

## Inspect or recover

To review unresolved entries, run this query against a copy of the upgraded database in a SQLite viewer. Compare the path with the original playlist and add only tracks you can identify. The issue records describe the upgrade and do not update after manual edits.

```sql
SELECT COALESCE(p.name, i.playlist_id) AS playlist, i.sort_order, i.track_path, i.reason
FROM playlist_upgrade_issues AS i
LEFT JOIN playlists AS p ON p.id = i.playlist_id
ORDER BY i.playlist_id, i.sort_order, i.source_rowid;
```

**Older path-based clients, including 0.7, cannot safely edit the upgraded file.** The application version is unchanged. Check every client before opening a shared library. An already converted 0.8 database keeps its existing ID rows and binary data. Entries discarded by a previous upgrade require a copy from before that upgrade.

1. Quit VAUX and any other clients. Keep the upgraded database and any matching `-wal`, `-shm` and `-journal` files together in a safe location outside the collection.
2. Copy the full pre-upgrade snapshot back into the original folder under the original filename, usually `collection.vaux`. Keep the snapshot itself. Avoid mixing sidecar files from different databases.
3. Open the recovered copy with the older client to use the former format. Opening it with this build starts the upgrade again. Later database edits are only in the saved upgraded file. The snapshot contains no audio files and cannot reverse audio file moves or edits.

## Verification

`VAUXTests/CollectionUpgradeTests.swift` uses temporary databases. It exercises rollback on insert, update and commit errors, retry, a WAL snapshot reopened read-only, collisions, ambiguous paths, missing parents, tied order, duplicates, existing binary data, invalid JSON, a fresh database and the collection and playlist services. The tests can run in a standalone Swift Testing executable with the VAUX app entry point omitted. The full test target also contains an unrelated syntax error in `TrackGroupServiceTests.swift` near line 967.

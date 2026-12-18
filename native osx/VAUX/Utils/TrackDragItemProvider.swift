import Foundation
import AppKit

/// Drag payloads for table rows.
///
/// Rows are dragged natively by the table (`TableRow.itemProvider`): AppKit asks every selected
/// row for its own item, so each provider carries one row. AppKit also asks on plain mouse-down,
/// so building a provider must stay cheap.
enum TrackDragItemProvider {
    /// Registers `public.file-url` for each existing local file (so Finder and DAWs accept the drop)
    /// and `public.plainText` with newline-separated paths for in-app targets (e.g. playlists).
    static func make(for tracks: [Track]) -> NSItemProvider {
        let provider = NSItemProvider()

        let paths = tracks.map(\.path).filter { !$0.isEmpty }
        let payload = paths.joined(separator: "\n")
        if !payload.isEmpty {
            provider.registerObject(payload as NSString, visibility: .all)
        }

        let fm = FileManager.default
        for track in tracks where !track.isUrl {
            let path = track.path
            guard !path.isEmpty, fm.fileExists(atPath: path) else { continue }
            let url = URL(fileURLWithPath: path)
            _ = provider.registerObject(url as NSURL, visibility: .all)
        }

        markTrackDrag()
        return provider
    }

    /// In-app only payload (newline-separated paths), resolved when a drop target reads it,
    /// so a folder row does not walk its whole subtree on every click.
    static func makeLazyPathList(_ paths: @escaping () -> [String]) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerObject(ofClass: NSString.self, visibility: .all) { completion in
            completion(paths().filter { !$0.isEmpty }.joined(separator: "\n") as NSString, nil)
            return nil
        }
        markTrackDrag()
        return provider
    }

    /// One track row for an AppKit table drag (`NSTableView` asks each dragged row for its
    /// item): plain text (the path) for in-app targets such as playlists, and the file URL for
    /// Finder and DAWs when the local file exists. Called only when a drag starts.
    static func makePasteboardItem(for track: Track) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if !track.path.isEmpty {
            item.setString(track.path, forType: .string)
            if !track.isUrl, FileManager.default.fileExists(atPath: track.path) {
                item.setString(URL(fileURLWithPath: track.path).absoluteString, forType: .fileURL)
            }
        }
        markTrackDrag()
        return item
    }

    /// Playlist drop targets refuse "organizational" drags (playlists, folders); a stale state
    /// from a cancelled sidebar drag must not block a track drop.
    private static func markTrackDrag() {
        Task { @MainActor in
            DragStateManager.shared.beginTrackDrag()
        }
    }
}

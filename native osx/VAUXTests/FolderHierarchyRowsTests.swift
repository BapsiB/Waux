import XCTest
@testable import VAUX

/// `FolderHierarchyManager.visibleRows` sorts folders one level at a time, only where expanded,
/// and memoizes the rows; expanding, sorting, searching or a new tree must still show up.
final class FolderHierarchyRowsTests: XCTestCase {

    private func track(_ id: Int, _ path: String) -> Track {
        Track(id: id, title: (path as NSString).lastPathComponent, artist: "", album: "", path: path, isUrl: false, duration: 0)
    }

    private let byTitle = [KeyPathComparator(\FolderHierarchyTableRow.titleSort)]
    private let byTitleDescending = [KeyPathComparator(\FolderHierarchyTableRow.titleSort, order: .reverse)]

    private func names(_ rows: [FolderHierarchyTableRow]) -> [String] {
        rows.map { row in
            switch row.kind {
            case .folder(let folder): return "\(row.depth):\(folder.name)/"
            case .track(let track): return "\(row.depth):\(track.title)"
            }
        }
    }

    private func makeManager() -> FolderHierarchyManager {
        let manager = FolderHierarchyManager()
        manager.buildHierarchy(from: [
            track(1, "/Music/b/z.mp3"),
            track(2, "/Music/b/a.mp3"),
            track(3, "/Music/a/c/x.mp3"),
            track(4, "/Music/m.mp3"),
        ], rootPath: "/Music")
        return manager
    }

    func testOnlyExpandedFoldersAreListedInSortOrder() {
        let manager = makeManager()
        let roots = manager.visibleRows(sortOrder: byTitle, query: TrackSearchQuery())
        XCTAssertEqual(roots.count, 1)
        guard case .folder(let root) = roots[0].kind else { return XCTFail("root is not a folder") }

        manager.expandedFolders = [root.path]
        XCTAssertEqual(names(manager.visibleRows(sortOrder: byTitle, query: TrackSearchQuery())),
                       ["0:Music/", "1:a/", "1:b/", "1:m.mp3"])

        manager.expandedFolders.insert("/Music/b")
        XCTAssertEqual(names(manager.visibleRows(sortOrder: byTitle, query: TrackSearchQuery())),
                       ["0:Music/", "1:a/", "1:b/", "2:a.mp3", "2:z.mp3", "1:m.mp3"])

        XCTAssertEqual(names(manager.visibleRows(sortOrder: byTitleDescending, query: TrackSearchQuery())),
                       ["0:Music/", "1:b/", "2:z.mp3", "2:a.mp3", "1:a/", "1:m.mp3"])
    }

    func testSearchFiltersTracksAndNewTreeReplacesRows() {
        let manager = makeManager()
        manager.expandedFolders = ["/Music", "/Music/b"]
        var query = TrackSearchQuery()
        query.text = "z"
        XCTAssertEqual(names(manager.visibleRows(sortOrder: byTitle, query: query)),
                       ["0:Music/", "1:a/", "1:b/", "2:z.mp3"])

        manager.buildHierarchy(from: [track(1, "/Music/b/renamed.mp3")], rootPath: "/Music")
        XCTAssertEqual(names(manager.visibleRows(sortOrder: byTitle, query: TrackSearchQuery())),
                       ["0:Music/", "1:b/", "2:renamed.mp3"])
    }
}

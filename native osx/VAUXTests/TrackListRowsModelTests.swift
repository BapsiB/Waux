import XCTest
@testable import VAUX

/// `TrackListRowsModel` caches each view's sorted order apart from row content. Edits that keep
/// a track's id (rename, rating) must still show up, and re-sort or re-filter when they matter.
/// (The former display cache was keyed by ids only and kept showing the old title.)
@MainActor
final class TrackListRowsModelTests: XCTestCase {

    private var collection: CollectionService!
    private var groups: TrackGroupService!
    private var model: TrackListRowsModel!

    override func setUp() async throws {
        collection = CollectionService()
        groups = TrackGroupService()
        model = TrackListRowsModel()
        collection.tracks = [
            track(1, "Alpha"),
            track(2, "Bravo"),
            track(3, "Charlie"),
            track(4, "Delta"),
        ]
        model.attach(collectionService: collection, trackGroupService: groups)
    }

    // MARK: - Helpers

    private func track(_ id: Int, _ title: String, rating: Int = 0) -> Track {
        Track(id: id, title: title, artist: "Band", album: "Disc", path: "/music/\(id).mp3",
              isUrl: false, duration: 1000 * id, rating: rating)
    }

    private func request(_ viewKey: String, ids: [Int]?, sortedBy keyPath: KeyPath<TrackDisplayItem, String>? = \TrackDisplayItem.track.title,
                         search: String = "") -> TrackListRowsModel.Request {
        TrackListRowsModel.Request(
            viewKey: viewKey,
            baseIds: ids,
            sortOrder: keyPath.map { [KeyPathComparator($0)] } ?? [],
            query: TrackSearchQuery(text: search)
        )
    }

    private func load(_ request: TrackListRowsModel.Request) async {
        model.request(request)
        await model.waitUntilIdle()
    }

    private var titles: [String] { model.rows.map(\.track.title) }

    /// Library changes reach the model on the main queue; wait for them, then for any re-sort.
    private func settle(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
            await model.waitUntilIdle()
        }
        XCTAssertTrue(condition(), "rows: \(titles)", file: file, line: line)
    }

    private func rename(_ id: Int, to title: String) {
        collection.tracks = collection.tracks.map { $0.id == id ? $0.withUpdates(["title": title]) : $0 }
    }

    // MARK: - Tests

    func testRenameShowsNewTitleAndResorts() async {
        await load(request("playlist", ids: [4, 2, 1]))
        XCTAssertEqual(titles, ["Alpha", "Bravo", "Delta"])

        rename(2, to: "Zulu")
        await settle { titles == ["Alpha", "Delta", "Zulu"] }
        XCTAssertEqual(model.rows.map(\.track.id), [1, 4, 2], "same tracks (ids kept), new order")
    }

    func testRenameInCachedViewShowsNewTitleOnReturn() async {
        await load(request("playlist", ids: [4, 2, 1]))
        await load(request("library", ids: nil))
        XCTAssertEqual(titles, ["Alpha", "Bravo", "Charlie", "Delta"])

        // Renamed while the playlist is not shown: its cached order must not keep the old row.
        rename(1, to: "Echo")
        await settle { titles == ["Bravo", "Charlie", "Delta", "Echo"] }

        await load(request("playlist", ids: [4, 2, 1]))
        XCTAssertEqual(titles, ["Bravo", "Delta", "Echo"])
    }

    func testRenameWithoutSortKeepsOrderButShowsNewTitle() async {
        await load(request("playlist", ids: [4, 2, 1], sortedBy: nil))
        XCTAssertEqual(titles, ["Delta", "Bravo", "Alpha"])

        rename(2, to: "Zulu")
        await settle { titles == ["Delta", "Zulu", "Alpha"] }
    }

    func testRenameRefiltersSearch() async {
        await load(request("library", ids: nil, search: "ar"))
        XCTAssertEqual(titles, ["Charlie"])

        rename(4, to: "Darling")
        await settle { titles == ["Charlie", "Darling"] }

        rename(3, to: "Cecil")
        await settle { titles == ["Darling"] }
    }

    func testRatingChangeShowsWithoutReorderingTitleSort() async {
        await load(request("library", ids: nil))
        collection.tracks = collection.tracks.map { $0.id == 3 ? $0.withUpdates(["rating": 5]) : $0 }
        await settle { model.rows.first(where: { $0.track.id == 3 })?.track.rating == 5 }
        XCTAssertEqual(titles, ["Alpha", "Bravo", "Charlie", "Delta"])
    }

    /// A slow request must never replace a newer selection.
    func testOnlyLatestRequestIsApplied() async {
        model.request(request("library", ids: nil))
        model.request(request("playlist", ids: [3, 1]))
        await model.waitUntilIdle()
        XCTAssertEqual(model.rowsViewKey, "playlist")
        XCTAssertEqual(titles, ["Alpha", "Charlie"])
    }
}

/// `TrackDisplayService` used to cache converted rows by track ids alone, so a renamed track
/// (same id) kept its old title.
final class TrackDisplayServiceRenameTests: XCTestCase {
    func testConvertingRenamedTrackShowsNewTitle() {
        let service = TrackDisplayService(trackGroupService: TrackGroupService())
        let original = Track(id: 7, title: "Old", artist: "", album: "", path: "/m/7.mp3", isUrl: false, duration: 0)
        XCTAssertEqual(service.convertTracksToDisplayItems([original]).map(\.track.title), ["Old"])

        let renamed = original.withUpdates(["title": "New"])
        XCTAssertEqual(service.convertTracksToDisplayItems([renamed]).map(\.track.title), ["New"])
    }
}

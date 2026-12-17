import XCTest
@testable import VAUX

/// `FolderHierarchyBuilder.buildHierarchy` used to walk up past `/` forever (`/..`, `/../..`, …)
/// whenever a track folder had no collection root above it. Every call here runs on a
/// background thread with a timeout so a regression fails the test instead of hanging the run.
final class FolderHierarchyBuilderTests: XCTestCase {

    private static let timeout: TimeInterval = 3

    // MARK: - Helpers

    private func track(_ path: String) -> Track {
        Track(title: (path as NSString).lastPathComponent, artist: "", album: "", path: path, isUrl: false, duration: 0)
    }

    /// Builds the hierarchy, or fails and returns nil if it does not finish in time.
    private func build(_ paths: [String], rootPath: String?, file: StaticString = #filePath, line: UInt = #line) -> [FolderNode]? {
        let tracks = paths.map(track)
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        Thread.detachNewThread {
            box.value = FolderHierarchyBuilder.buildHierarchy(from: tracks, rootPath: rootPath)
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.timeout) == .success else {
            XCTFail("buildHierarchy(rootPath: \(String(describing: rootPath))) did not finish within \(Self.timeout)s", file: file, line: line)
            return nil
        }
        return box.value
    }

    private final class ResultBox: @unchecked Sendable {
        var value: [FolderNode]?
    }

    private func allNodes(_ nodes: [FolderNode]) -> [FolderNode] {
        nodes.flatMap { [$0] + allNodes($0.children) }
    }

    private func trackPaths(_ nodes: [FolderNode]) -> [String] {
        nodes.flatMap(\.allTracks).map(\.path).sorted()
    }

    private func assertSaneTree(_ nodes: [FolderNode], containing paths: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(trackPaths(nodes), paths.sorted(), "every track appears exactly once", file: file, line: line)
        for node in allNodes(nodes) {
            XCTAssertFalse(node.path.contains(".."), "no `..` in \(node.path)", file: file, line: line)
            XCTAssertNotEqual(node.path, "/", "the filesystem root is not a folder node", file: file, line: line)
        }
    }

    // MARK: - No root (the hang)

    private let scattered = [
        "/Users/dj/Music/House/a.mp3",
        "/opt/samples/b.wav",
        "/Volumes/Ext/DJ/Techno/c.mp3",
        "/Volumes/Ext/DJ/d.mp3",
        "/Volumes/Other/e.mp3",
    ]

    func testNoCommonRootAndNilRootFinishes() throws {
        let nodes = try XCTUnwrap(build(scattered, rootPath: nil))
        assertSaneTree(nodes, containing: scattered)
        // Per volume, the top level starts at the deepest common ancestor; on the boot volume
        // (no common ancestor below `/`) it starts at the first-level folders.
        XCTAssertEqual(Set(nodes.map(\.path)), ["/Users", "/opt", "/Volumes/Ext/DJ", "/Volumes/Other"])
        let dj = try XCTUnwrap(nodes.first { $0.path == "/Volumes/Ext/DJ" })
        XCTAssertEqual(dj.children.map(\.path), ["/Volumes/Ext/DJ/Techno"])
        XCTAssertEqual(dj.tracks.map(\.path), ["/Volumes/Ext/DJ/d.mp3"])
    }

    func testEmptyRootBehavesLikeNilRoot() throws {
        let nilTree = try XCTUnwrap(build(scattered, rootPath: nil))
        for root in ["", "   "] {
            let nodes = try XCTUnwrap(build(scattered, rootPath: root))
            XCTAssertEqual(Set(allNodes(nodes).map(\.path)), Set(allNodes(nilTree).map(\.path)), "rootPath \"\(root)\"")
        }
    }

    func testSlashRootBehavesLikeNilRoot() throws {
        let nilTree = try XCTUnwrap(build(scattered, rootPath: nil))
        let nodes = try XCTUnwrap(build(scattered, rootPath: "/"))
        XCTAssertEqual(Set(allNodes(nodes).map(\.path)), Set(allNodes(nilTree).map(\.path)))
    }

    func testSingleFolderWithNoRootIsOneTopLevelNode() throws {
        let paths = ["/Users/dj/Music/a.mp3", "/Users/dj/Music/b.mp3"]
        let nodes = try XCTUnwrap(build(paths, rootPath: nil))
        XCTAssertEqual(nodes.map(\.path), ["/Users/dj/Music"])
        XCTAssertEqual(nodes.first?.tracks.count, 2)
    }

    func testTracksOutsideTheRootFinish() throws {
        let paths = [
            "/Users/dj/Music/House/a.mp3",
            "/Users/dj/Downloads/b.mp3",
            "/Volumes/Ext/c.mp3",
        ]
        let nodes = try XCTUnwrap(build(paths, rootPath: "/Users/dj/Music"))
        assertSaneTree(nodes, containing: paths)
        XCTAssertEqual(Set(nodes.map(\.path)), ["/Users/dj/Music", "/Users/dj/Downloads", "/Volumes/Ext"])
    }

    func testRootAboveVolumeStopsAtVolumeRoot() throws {
        let paths = ["/Volumes/Ext/DJ/a.mp3", "/Volumes/Ext/b.mp3"]
        let nodes = try XCTUnwrap(build(paths, rootPath: "/Volumes"))
        assertSaneTree(nodes, containing: paths)
        XCTAssertEqual(nodes.map(\.path), ["/Volumes/Ext"])
    }

    // MARK: - Path normalisation

    func testDotDotAndTrailingSlashesAreStandardised() throws {
        let paths = ["/Users/dj/Music/Old/../House/a.mp3", "/Users/dj/Music/./House/b.mp3"]
        let nodes = try XCTUnwrap(build(paths, rootPath: "/Users/dj/Music/"))
        XCTAssertEqual(nodes.map(\.path), ["/Users/dj/Music"])
        XCTAssertEqual(nodes.first?.children.map(\.path), ["/Users/dj/Music/House"])
        XCTAssertEqual(nodes.first?.children.first?.tracks.count, 2)
    }

    func testRootIsMatchedByPathComponentNotStringPrefix() throws {
        let paths = ["/Music/a.mp3", "/Musicals/b.mp3"]
        let nodes = try XCTUnwrap(build(paths, rootPath: "/Music"))
        assertSaneTree(nodes, containing: paths)
        XCTAssertEqual(Set(nodes.map(\.path)), ["/Music", "/Musicals"])
        XCTAssertTrue(nodes.first { $0.path == "/Music" }?.children.isEmpty ?? false)
    }

    // MARK: - Normal collections (unchanged)

    func testNormalRootTree() throws {
        let root = "/Users/dj/Music"
        let paths = [
            "\(root)/top.mp3",
            "\(root)/House/Deep/a.mp3",
            "\(root)/House/b.mp3",
            "\(root)/Techno/Minimal/Berlin/c.mp3",
        ]
        let nodes = try XCTUnwrap(build(paths, rootPath: root))
        XCTAssertEqual(nodes.count, 1)
        let rootNode = try XCTUnwrap(nodes.first)
        XCTAssertEqual(rootNode.path, root)
        XCTAssertEqual(rootNode.name, "Music")
        XCTAssertEqual(rootNode.level, 0)
        XCTAssertEqual(rootNode.tracks.map(\.path), ["\(root)/top.mp3"])
        XCTAssertEqual(rootNode.children.map(\.name), ["House", "Techno"])

        let house = rootNode.children[0]
        XCTAssertEqual(house.level, 0)
        XCTAssertEqual(house.children.map(\.path), ["\(root)/House/Deep"])
        XCTAssertEqual(house.children.first?.level, 1)
        XCTAssertEqual(house.tracks.map(\.path), ["\(root)/House/b.mp3"])

        // Folder-only ancestors between the root and a track folder are kept.
        let techno = rootNode.children[1]
        XCTAssertTrue(techno.tracks.isEmpty)
        XCTAssertEqual(techno.children.first?.children.first?.path, "\(root)/Techno/Minimal/Berlin")
        XCTAssertEqual(techno.children.first?.children.first?.level, 2)
    }

    func testTracksDirectlyInRootOnly() throws {
        let paths = ["/Volumes/Ext/Library/a.mp3", "/Volumes/Ext/Library/b.mp3"]
        let nodes = try XCTUnwrap(build(paths, rootPath: "/Volumes/Ext/Library"))
        XCTAssertEqual(nodes.map(\.path), ["/Volumes/Ext/Library"])
        XCTAssertEqual(nodes.first?.tracks.count, 2)
        XCTAssertTrue(nodes.first?.children.isEmpty ?? false)
    }
}

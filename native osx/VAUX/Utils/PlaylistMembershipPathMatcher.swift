import Foundation

/// A path is safe to migrate only when it identifies one library row.
/// A filename alone cannot prove that a missing file moved to a different folder.
struct PlaylistPathLookup {
    enum Match: Equatable {
        case found(Int)
        case ambiguous
        case missing
    }

    private let root: String?
    private var paths: [String: Match] = [:]
    private var filenames: [String: Match] = [:]

    init(idAndPaths: [(id: Int, path: String)], collectionRootPath: String?, databasePath: String?) {
        root = collectionRootPath ?? databasePath.map { ($0 as NSString).deletingLastPathComponent }
        paths.reserveCapacity(idAndPaths.count)
        for (id, path) in idAndPaths where !path.isEmpty {
            let key = canonicalPath(path)
            Self.add(id, for: key, to: &paths)
            Self.add(id, for: (key as NSString).lastPathComponent, to: &filenames)
        }
    }

    private static func add(_ id: Int, for key: String, to index: inout [String: Match]) {
        if let match = index[key], match != .found(id) {
            index[key] = .ambiguous
        } else {
            index[key] = .found(id)
        }
    }

    func match(_ path: String) -> Match {
        guard !path.isEmpty else { return .missing }
        let key = canonicalPath(path)
        if let match = paths[key] { return match }
        let filename = (key as NSString).lastPathComponent
        return filenames[filename] == .ambiguous ? .ambiguous : .missing
    }

    func resolve(_ path: String) -> Int? {
        guard case .found(let id) = match(path) else { return nil }
        return id
    }

    private func canonicalPath(_ path: String) -> String {
        // Preserve remote URLs as opaque identifiers. Normalize local paths
        // lexically, without resolving symlinks or probing an offline volume.
        if path.contains("://") { return path }
        let full = path.hasPrefix("/") ? path : root.map { ($0 as NSString).appendingPathComponent(path) } ?? path
        var parts: [Substring] = []
        for part in full.split(separator: "/") where part != "." {
            if part == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                    continue
                }
                if full.hasPrefix("/") { continue }
            }
            parts.append(part)
        }
        if full.hasPrefix("/private/tmp/") || full.hasPrefix("/private/var/") || full.hasPrefix("/private/etc/") {
            parts.removeFirst()
        }
        return (full.hasPrefix("/") ? "/" : "") + parts.joined(separator: "/")
    }
}

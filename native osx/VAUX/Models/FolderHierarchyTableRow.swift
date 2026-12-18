import Foundation
import SwiftUI

// MARK: - Table row (folders + tracks)

struct FolderHierarchyTableRow: Identifiable, Hashable {
    enum Kind: Hashable {
        case folder(FolderNode)
        case track(Track)
    }

    let kind: Kind
    let depth: Int

    var id: String {
        switch kind {
        case .folder(let node):
            return "folder:\(node.path)"
        case .track(let track):
            return "track:\(track.id ?? -1)"
        }
    }

    var folderNode: FolderNode? {
        if case .folder(let n) = kind { return n }
        return nil
    }

    var track: Track? {
        if case .track(let t) = kind { return t }
        return nil
    }

    // MARK: Sort keys (align with TrackTable / Track column values)

    var titleSort: String {
        switch kind {
        case .folder(let n): return n.displayName
        case .track(let t): return t.title
        }
    }

    var artistSort: String {
        switch kind {
        case .folder: return ""
        case .track(let t): return t.artist
        }
    }

    var albumSort: String {
        switch kind {
        case .folder: return ""
        case .track(let t): return t.album
        }
    }

    var formattedDurationSort: String {
        switch kind {
        case .folder: return ""
        case .track(let t): return t.formattedDuration
        }
    }

    var ratingSort: Int {
        switch kind {
        case .folder: return Int.min
        case .track(let t): return t.rating
        }
    }

    var dateAddedSortValue: Int {
        switch kind {
        case .folder: return Int.min
        case .track(let t): return t.dateAddedSortValue
        }
    }

    var composerSort: String {
        switch kind {
        case .folder: return ""
        case .track(let t): return t.composerText
        }
    }

    var generalTagsCount: Int {
        switch kind {
        case .folder: return 0
        case .track(let t): return t.generalTags.count
        }
    }

    var waveformPointCount: Int {
        switch kind {
        case .folder: return 0
        case .track(let t): return t.waveformPointCount
        }
    }
}

// MARK: - Compare rows (KeyPathComparator chain)

enum FolderHierarchyTableRowSorting {
    static func compare(
        _ a: FolderHierarchyTableRow,
        _ b: FolderHierarchyTableRow,
        sortOrder: [KeyPathComparator<FolderHierarchyTableRow>]
    ) -> Bool {
        for cmp in sortOrder {
            let r = cmp.compare(a, b)
            if r == .orderedAscending { return true }
            if r == .orderedDescending { return false }
        }
        return a.id < b.id
    }
}

// MARK: - Sibling sort (applied per expanded folder by `FolderHierarchyManager`)

enum FolderHierarchySorter {
    /// Sibling folders in table order. Folders and tracks are sorted apart (folders are listed
    /// first), with the same comparison and tie-break as one merged sort.
    static func sortedFolders(_ folders: [FolderNode], sortOrder: [KeyPathComparator<FolderHierarchyTableRow>]) -> [FolderNode] {
        folders.sorted { a, b in
            FolderHierarchyTableRowSorting.compare(
                FolderHierarchyTableRow(kind: .folder(a), depth: 0),
                FolderHierarchyTableRow(kind: .folder(b), depth: 0),
                sortOrder: sortOrder
            )
        }
    }

    /// A folder's own tracks in table order.
    static func sortedTracks(_ tracks: [Track], sortOrder: [KeyPathComparator<FolderHierarchyTableRow>]) -> [Track] {
        tracks.sorted { a, b in
            FolderHierarchyTableRowSorting.compare(
                FolderHierarchyTableRow(kind: .track(a), depth: 0),
                FolderHierarchyTableRow(kind: .track(b), depth: 0),
                sortOrder: sortOrder
            )
        }
    }
}

import Foundation
import SwiftUI

// MARK: - Fields that order or filter a list

/// Track fields a list's order or filter can depend on. An edit only invalidates cached
/// orders (and library-wide ranks) that use one of the fields it changed.
struct TrackFields: OptionSet, Hashable {
    let rawValue: Int

    static let title = TrackFields(rawValue: 1 << 0)
    static let artist = TrackFields(rawValue: 1 << 1)
    static let album = TrackFields(rawValue: 1 << 2)
    static let duration = TrackFields(rawValue: 1 << 3)
    static let rating = TrackFields(rawValue: 1 << 4)
    static let dateAdded = TrackFields(rawValue: 1 << 5)
    static let tags = TrackFields(rawValue: 1 << 6)
    static let source = TrackFields(rawValue: 1 << 7)
    static let waveform = TrackFields(rawValue: 1 << 8)
    /// Composer, genre, comment, album artist: searched, not sortable in the table.
    static let otherSearchable = TrackFields(rawValue: 1 << 9)
    /// Anything else shown in a row (year, BPM, markers...): content only.
    static let otherContent = TrackFields(rawValue: 1 << 10)

    static let searchable: TrackFields = [.title, .artist, .album, .tags, .otherSearchable]

    /// The fields that differ between two versions of the same track.
    static func changed(from a: Track, to b: Track) -> TrackFields {
        var fields: TrackFields = []
        if a.title != b.title { fields.insert(.title) }
        if a.artist != b.artist { fields.insert(.artist) }
        if a.album != b.album { fields.insert(.album) }
        if a.duration != b.duration { fields.insert(.duration) }
        if a.rating != b.rating { fields.insert(.rating) }
        if a.dateAdded != b.dateAdded { fields.insert(.dateAdded) }
        if a.generalTags != b.generalTags { fields.insert(.tags) }
        if a.isUrl != b.isUrl || a.path != b.path { fields.insert(.source) }
        if a.waveformStatus != b.waveformStatus { fields.insert(.waveform) }
        if a.composer != b.composer || a.genre != b.genre || a.comment != b.comment || a.albumArtist != b.albumArtist {
            fields.insert(.otherSearchable)
        }
        if a.year != b.year || a.trackNumber != b.trackNumber || a.discNumber != b.discNumber
            || a.bpm != b.bpm || a.timeMarkers != b.timeMarkers {
            fields.insert(.otherContent)
        }
        return fields
    }
}

// MARK: - Search

/// A snapshot of the search box and its options, usable off the main actor.
struct TrackSearchQuery: Hashable {
    var text: String = ""
    var inTitle = true
    var inArtist = true
    var inAlbum = true
    var inTags = true
    var inComposer = true
    var inGenre = true
    var inComment = true
    var inAlbumArtist = true

    var isActive: Bool { !text.isEmpty }

    /// Same options, different text: results for `text` can only narrow when it grows.
    func sameOptions(as other: TrackSearchQuery) -> Bool {
        var a = self
        a.text = other.text
        return a == other
    }

    func matches(_ track: Track) -> Bool {
        guard !text.isEmpty else { return true }
        let term = text.lowercased()
        if inTitle && track.title.localizedCaseInsensitiveContains(term) { return true }
        if inArtist && track.artist.localizedCaseInsensitiveContains(term) { return true }
        if inAlbum && track.album.localizedCaseInsensitiveContains(term) { return true }
        if inTags {
            for tag in track.generalTags where tag.localizedCaseInsensitiveContains(term) { return true }
        }
        if inComposer, let composer = track.composer, !composer.isEmpty,
           composer.localizedCaseInsensitiveContains(term) { return true }
        if inGenre, let genre = track.genre, !genre.isEmpty,
           genre.localizedCaseInsensitiveContains(term) { return true }
        if inComment && !track.comment.isEmpty && track.comment.localizedCaseInsensitiveContains(term) { return true }
        if inAlbumArtist, let albumArtist = track.albumArtist, !albumArtist.isEmpty,
           albumArtist.localizedCaseInsensitiveContains(term) { return true }
        return false
    }
}

// MARK: - Sorting

/// The table's sort order, reduced to plain track fields so it can be applied to
/// pre-extracted values instead of through `KeyPathComparator` (which copies the whole
/// `Track` out of the enum for every comparison: ~10x slower).
struct TrackSortSpec: Hashable {
    enum Field: Hashable {
        case title, artist, album, duration, rating, dateAdded, waveform, tagCount, source
    }
    struct Key: Hashable {
        let field: Field
        let ascending: Bool
    }
    let keys: [Key]

    /// `nil` when the order uses a key path this type does not know (callers then fall
    /// back to the comparators themselves).
    init?(_ sortOrder: [KeyPathComparator<TrackDisplayItem>]) {
        var keys: [Key] = []
        for comparator in sortOrder {
            guard let field = Self.field(for: comparator.keyPath) else { return nil }
            keys.append(Key(field: field, ascending: comparator.order == .forward))
        }
        self.keys = keys
    }

    private static let knownPaths: [(PartialKeyPath<TrackDisplayItem>, Field)] = [
        (\TrackDisplayItem.track.title, .title),
        (\TrackDisplayItem.track.artist, .artist),
        (\TrackDisplayItem.track.album, .album),
        (\TrackDisplayItem.track.formattedDuration, .duration),
        (\TrackDisplayItem.track.rating, .rating),
        (\TrackDisplayItem.track.dateAddedSortValue, .dateAdded),
        (\TrackDisplayItem.track.waveformPointCount, .waveform),
        (\TrackDisplayItem.track.generalTags.count, .tagCount),
        (\TrackDisplayItem.track.sourceType.rawValue, .source),
    ]

    private static func field(for keyPath: PartialKeyPath<TrackDisplayItem>) -> Field? {
        knownPaths.first { $0.0 == keyPath }?.1
    }

    /// Fields whose edits change this order.
    var fields: TrackFields {
        var fields: TrackFields = []
        for key in keys {
            switch key.field {
            case .title: fields.insert(.title)
            case .artist: fields.insert(.artist)
            case .album: fields.insert(.album)
            case .duration: fields.insert(.duration)
            case .rating: fields.insert(.rating)
            case .dateAdded: fields.insert(.dateAdded)
            case .waveform: fields.insert(.waveform)
            case .tagCount: fields.insert(.tags)
            case .source: fields.insert(.source)
            }
        }
        return fields
    }

    /// Same results as the table's comparators: strings use `localizedStandard` (what
    /// `TableColumn(value:)` uses for `String`), everything else `<`.
    func compare(_ a: Track, _ b: Track) -> ComparisonResult {
        for key in keys {
            let result: ComparisonResult
            switch key.field {
            case .title: result = a.title.localizedStandardCompare(b.title)
            case .artist: result = a.artist.localizedStandardCompare(b.artist)
            case .album: result = a.album.localizedStandardCompare(b.album)
            case .duration: result = a.formattedDuration.localizedStandardCompare(b.formattedDuration)
            case .rating: result = Self.compare(a.rating, b.rating)
            case .dateAdded: result = Self.compare(a.dateAddedSortValue, b.dateAddedSortValue)
            case .waveform: result = Self.compare(a.waveformPointCount, b.waveformPointCount)
            case .tagCount: result = Self.compare(a.generalTags.count, b.generalTags.count)
            case .source: result = a.sourceType.rawValue.localizedStandardCompare(b.sourceType.rawValue)
            }
            if result != .orderedSame {
                return key.ascending ? result : (result == .orderedAscending ? .orderedDescending : .orderedAscending)
            }
        }
        return .orderedSame
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (b < a ? .orderedDescending : .orderedSame)
    }

    /// Dense ranks of every track in `library` for this order (equal keys share a rank).
    /// Sorting a view by rank gives the same order as `compare`, at the cost of integer
    /// comparisons; the ranks are built once per library and order.
    func ranks(of library: [Track], isCancelled: () -> Bool) -> [Int: Int]? {
        var order = Array(library.indices)
        var cancelled = false
        order.sort { i, j in
            if cancelled { return false }
            if (i & 0x3FF) == 0, isCancelled() { cancelled = true }
            let r = compare(library[i], library[j])
            return r == .orderedSame ? i < j : r == .orderedAscending
        }
        if cancelled { return nil }
        var ranks: [Int: Int] = [:]
        ranks.reserveCapacity(library.count)
        var rank = 0
        for (position, index) in order.enumerated() {
            if position > 0, compare(library[order[position - 1]], library[index]) != .orderedSame { rank += 1 }
            if let id = library[index].id { ranks[id] = rank }
        }
        return ranks
    }
}

// MARK: - Computing a list's rows

/// Builds a list's rows (grouping, search, group-aware sort, collapsed groups) from plain
/// values, so it can run off the main actor. Same rules as the former main-thread pipeline
/// (`TrackDisplayService` + `SearchService.filterDisplayItems` + `filterCollapsedGroups`):
/// - search filters tracks first; grouping then sees only the matching tracks;
/// - a group shows as a container only when all its tracks are in the (filtered) list;
///   otherwise its tracks are listed individually;
/// - an expanded group's members follow its container (main track first, then by title),
///   except while searching (containers only).
/// The order is group-aware: containers sort among individual tracks by their main track.
enum TrackRowComputation {
    struct Input {
        var base: [Track]
        var groups: [TrackGroup]
        var query: TrackSearchQuery
        /// Track ids known to match a shorter prefix of `query.text` (incremental search).
        var candidates: Set<Int>?
        var sortOrder: [KeyPathComparator<TrackDisplayItem>]
        var spec: TrackSortSpec?
        var ranks: [Int: Int]?
        /// Build `ranks` from this library when none are given.
        var rankLibrary: [Track]?
    }

    struct Output {
        var items: [TrackDisplayItem]
        /// Ids of tracks matching `query` (nil when not searching).
        var matched: Set<Int>?
        var builtRanks: [Int: Int]?
    }

    private enum Unit {
        case track(Track)
        case group(TrackGroup, main: Track, all: [Track], members: [Track])
        var representative: Track {
            switch self {
            case .track(let track): return track
            case .group(_, let main, _, _): return main
            }
        }
    }

    /// `nil` when cancelled.
    static func run(_ input: Input, isCancelled: () -> Bool = { Task.isCancelled }) -> Output? {
        // Search first (track level); groups then use the matched set.
        var matched: Set<Int>?
        if input.query.isActive {
            var set = Set<Int>()
            for (i, track) in input.base.enumerated() {
                if (i & 0x3FF) == 0, isCancelled() { return nil }
                guard let id = track.id else { continue }
                if let candidates = input.candidates, !candidates.contains(id) { continue }
                if input.query.matches(track) { set.insert(id) }
            }
            matched = set
        }

        let tracks: [Track]
        if let matched {
            tracks = input.base.filter { $0.id.map(matched.contains) ?? false }
        } else {
            tracks = input.base
        }

        var groupByTrack: [Int: Int] = [:]
        for (index, group) in input.groups.enumerated() {
            for id in group.trackIds { groupByTrack[id] = index }
        }
        var byId: [Int: Track] = [:]
        if !groupByTrack.isEmpty {
            byId.reserveCapacity(tracks.count)
            for track in tracks { if let id = track.id { byId[id] = track } }
        }

        var units: [Unit] = []
        units.reserveCapacity(tracks.count)
        var processed = Set<Int>()
        for (i, track) in tracks.enumerated() {
            if (i & 0x3FF) == 0, isCancelled() { return nil }
            guard let id = track.id else {
                units.append(.track(track))
                continue
            }
            if processed.contains(id) { continue }
            if let groupIndex = groupByTrack[id] {
                let group = input.groups[groupIndex]
                let all = group.trackIds.compactMap { byId[$0] }
                if all.count == group.trackIds.count, let main = byId[group.mainTrackId] {
                    processed.formUnion(group.trackIds)
                    var members: [Track] = []
                    if group.isExpanded && matched == nil {
                        members = all.sorted { a, b in
                            if a.id == group.mainTrackId { return true }
                            if b.id == group.mainTrackId { return false }
                            return a.title < b.title
                        }
                    }
                    units.append(.group(group, main: main, all: all, members: members))
                    continue
                }
            }
            processed.insert(id)
            units.append(.track(track))
        }
        if isCancelled() { return nil }

        // Sort units by their representative track; ties keep list order (stable).
        var builtRanks: [Int: Int]?
        var ranks = input.ranks
        if ranks == nil, let spec = input.spec, let library = input.rankLibrary {
            guard let built = spec.ranks(of: library, isCancelled: isCancelled) else { return nil }
            builtRanks = built
            ranks = built
        }
        var order = Array(units.indices)
        if !input.sortOrder.isEmpty {
            if input.spec != nil, let ranks {
                let keys = units.map { unit in unit.representative.id.flatMap { ranks[$0] } ?? Int.max }
                order.sort { keys[$0] != keys[$1] ? keys[$0] < keys[$1] : $0 < $1 }
            } else if let spec = input.spec {
                let reps = units.map(\.representative)
                order.sort { i, j in
                    let r = spec.compare(reps[i], reps[j])
                    return r == .orderedSame ? i < j : r == .orderedAscending
                }
            } else {
                // Unknown key path: use the comparators on representative rows (slow path).
                let reps = units.map { TrackDisplayItem.individual($0.representative) }
                order.sort { i, j in
                    for comparator in input.sortOrder {
                        let r = comparator.compare(reps[i], reps[j])
                        if r != .orderedSame { return r == .orderedAscending }
                    }
                    return i < j
                }
            }
        }
        if isCancelled() { return nil }

        var items: [TrackDisplayItem] = []
        items.reserveCapacity(units.count)
        for index in order {
            switch units[index] {
            case .track(let track):
                items.append(.individual(track))
            case .group(let group, let main, let all, let members):
                items.append(.container(GroupedTrack(group: group, mainTrack: main, allTracks: all)))
                for member in members { items.append(.groupMember(member, groupId: group.id)) }
            }
        }
        return Output(items: items, matched: matched, builtRanks: builtRanks)
    }
}

import Foundation
import Combine
import SwiftUI

/// Rows of the main track list, per view (library, a playlist, a playlist folder).
///
/// - Orders are cached per view, sort and search, apart from row content: a revisit with
///   a cache hit applies its rows at once, with each row's current track values.
/// - A miss computes search, grouping and sort off the main actor. Only the latest
///   request is applied (generation token; older tasks are cancelled).
/// - An edit refreshes row content at once. It drops the cached orders (and library-wide
///   ranks) that depend on a changed field, and the visible list is re-sorted or
///   re-filtered when that matters.
/// - Selection and scroll position are kept per view.
///
/// Owned by `MainContentArea`, so it survives switching views and the folder layout.
@MainActor
final class TrackListRowsModel: ObservableObject {
    struct Request: Equatable {
        var viewKey: String
        /// Track ids of the view in their own order; `nil` for the whole library.
        var baseIds: [Int]?
        var sortOrder: [KeyPathComparator<TrackDisplayItem>]
        var query: TrackSearchQuery
    }

    struct ViewState {
        var selection: Set<TrackDisplayItem.ID> = []
        /// Row at the top of the viewport (and its index then), and how far it was scrolled past.
        var topRowId: TrackDisplayItem.ID?
        var topRowIndex: Int?
        var topRowOffset: CGFloat = 0
    }

    /// The rows on screen.
    @Published private(set) var rows: [TrackDisplayItem] = []
    /// The view `rows` belong to (may lag `currentRequest` while a miss is computed).
    @Published private(set) var rowsViewKey: String?
    /// Bumped whenever `rows` are applied for a different view than before.
    @Published private(set) var viewChangeCount = 0
    /// True while the latest request has been computing for a moment.
    @Published private(set) var showsProgress = false

    private(set) var currentRequest: Request?

    private weak var collectionService: CollectionService?
    private weak var trackGroupService: TrackGroupService?
    private var cancellables = Set<AnyCancellable>()

    private var generation = 0
    private var task: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?

    /// Last library seen, to find which tracks and fields an update changed.
    private var library: [Track] = []
    /// Bumped on every change of track values (content); cached rows carry the version
    /// they were built with.
    private var contentVersion = 0
    /// Bumped when tracks are added, removed or reordered in the library.
    private var libraryVersion = 0
    private var groupsSignature = 0

    private struct CacheKey: Hashable {
        var viewKey: String
        var sortOrder: [KeyPathComparator<TrackDisplayItem>]
        var query: TrackSearchQuery
        var groupsSignature: Int
        var libraryVersion: Int
    }
    private struct CacheEntry {
        var baseIds: [Int]?
        var items: [TrackDisplayItem]
        var contentVersion: Int
        var fields: TrackFields
        var lastUse: Int
    }
    private var cache: [CacheKey: CacheEntry] = [:]
    private var useClock = 0
    /// Rows kept across all cached entries (a 50k library entry is ~10 MB).
    private let maxCachedRows = 150_000

    /// Library-wide dense ranks per sort, shared by every view.
    private var ranks: [TrackSortSpec: [Int: Int]] = [:]

    /// Last search result, for narrowing as the user types.
    private struct SearchMemo {
        var viewKey: String
        var baseIds: [Int]?
        var libraryVersion: Int
        var query: TrackSearchQuery
        var matched: Set<Int>
    }
    private var searchMemo: SearchMemo?

    private var viewStates: [String: ViewState] = [:]

    // MARK: Setup

    func attach(collectionService: CollectionService, trackGroupService: TrackGroupService) {
        guard self.collectionService !== collectionService || self.trackGroupService !== trackGroupService else { return }
        cancellables.removeAll()
        self.collectionService = collectionService
        self.trackGroupService = trackGroupService
        library = collectionService.tracks
        groupsSignature = Self.signature(of: trackGroupService.groups)
        resetCaches()
        viewStates.removeAll()

        // Delivered on the main queue (a few writers are not on the main thread), one turn later.
        collectionService.tracksPublisher
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tracks in
                MainActor.assumeIsolated { self?.libraryDidChange(tracks) }
            }
            .store(in: &cancellables)
        trackGroupService.$groups
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] groups in
                MainActor.assumeIsolated { self?.groupsDidChange(groups) }
            }
            .store(in: &cancellables)
        collectionService.collectionGenerationDidChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.resetCaches()
                    self?.viewStates.removeAll()
                }
            }
            .store(in: &cancellables)
    }

    private func resetCaches() {
        cache.removeAll()
        ranks.removeAll()
        searchMemo = nil
        libraryVersion &+= 1
        contentVersion &+= 1
    }

    // MARK: Per-view selection and scroll

    func viewState(for viewKey: String) -> ViewState {
        viewStates[viewKey] ?? ViewState()
    }

    func saveViewState(_ state: ViewState, for viewKey: String) {
        viewStates[viewKey] = state
    }

    // MARK: Requests

    /// Shows `request`'s rows: at once from the cache, otherwise after computing them off
    /// the main actor (the previous rows stay until then).
    func request(_ request: Request, force: Bool = false) {
        guard let collectionService, let trackGroupService else { return }
        if !force, request == currentRequest { return }
        currentRequest = request
        generation &+= 1
        task?.cancel()
        task = nil

        let key = cacheKey(for: request)
        if var entry = cache[key], entry.baseIds == request.baseIds {
            if entry.contentVersion != contentVersion {
                entry.items = rematerialize(entry.items)
                entry.contentVersion = contentVersion
            }
            useClock &+= 1
            entry.lastUse = useClock
            cache[key] = entry
            apply(entry.items, viewKey: request.viewKey)
            return
        }

        let base = request.baseIds.map { collectionService.tracks(ids: $0) } ?? collectionService.tracks
        let spec = TrackSortSpec(request.sortOrder)
        let cachedRanks = spec.flatMap { ranks[$0] }
        // Library-wide ranks pay off for big lists; small playlists sort directly.
        let wantsRanks = spec != nil && !request.sortOrder.isEmpty && cachedRanks == nil
            && base.count >= max(2_000, collectionService.tracks.count / 4)
        var candidates: Set<Int>?
        if let memo = searchMemo, request.query.isActive,
           memo.viewKey == request.viewKey, memo.baseIds == request.baseIds,
           memo.libraryVersion == libraryVersion, memo.query.sameOptions(as: request.query),
           request.query.text.lowercased().hasPrefix(memo.query.text.lowercased()) {
            candidates = memo.matched
        }
        let input = TrackRowComputation.Input(
            base: base,
            groups: trackGroupService.groups,
            query: request.query,
            candidates: candidates,
            sortOrder: request.sortOrder,
            spec: spec,
            ranks: cachedRanks,
            rankLibrary: wantsRanks ? collectionService.tracks : nil
        )
        let generation = generation
        let builtWith = contentVersion
        let libraryVersion = libraryVersion
        startProgressTimer(generation: generation)
        task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let output = TrackRowComputation.run(input) else { return }
            await self?.finish(output, request: request, key: key, spec: spec,
                               generation: generation, builtWith: builtWith, libraryVersion: libraryVersion)
        }
    }

    /// Waits for the request in flight (tests).
    func waitUntilIdle() async {
        while let task {
            await task.value
            if self.task == task { self.task = nil }
        }
    }

    private func finish(_ output: TrackRowComputation.Output, request: Request, key: CacheKey, spec: TrackSortSpec?,
                        generation: Int, builtWith: Int, libraryVersion: Int) {
        guard generation == self.generation, libraryVersion == self.libraryVersion else { return }
        task = nil
        var items = output.items
        var version = builtWith
        if builtWith != contentVersion {
            // Edited while computing: show current values now; the order follows if it changed.
            items = rematerialize(items)
            version = contentVersion
        }
        if let spec, let built = output.builtRanks, ranks[spec] == nil {
            if ranks.count >= 4 { ranks.removeAll() }
            ranks[spec] = built
        }
        if let matched = output.matched {
            searchMemo = SearchMemo(viewKey: request.viewKey, baseIds: request.baseIds, libraryVersion: libraryVersion,
                                    query: request.query, matched: matched)
        }
        var fields = spec?.fields ?? TrackFields(rawValue: ~0)
        if request.query.isActive { fields.formUnion(.searchable) }
        if !(trackGroupService?.groups.isEmpty ?? true) { fields.insert(.title) } // members sort by title
        useClock &+= 1
        cache[key] = CacheEntry(baseIds: request.baseIds, items: items, contentVersion: version, fields: fields, lastUse: useClock)
        trimCache()
        apply(items, viewKey: request.viewKey)
    }

    private func apply(_ items: [TrackDisplayItem], viewKey: String) {
        progressTask?.cancel()
        progressTask = nil
        if showsProgress { showsProgress = false }
        rows = items
        if rowsViewKey != viewKey {
            rowsViewKey = viewKey
            viewChangeCount &+= 1
        }
    }

    private func startProgressTimer(generation: Int) {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.generation == generation, self.task != nil else { return }
            self.showsProgress = true
        }
    }

    private func cacheKey(for request: Request) -> CacheKey {
        CacheKey(viewKey: request.viewKey, sortOrder: request.sortOrder, query: request.query,
                 groupsSignature: groupsSignature, libraryVersion: libraryVersion)
    }

    private func trimCache() {
        var total = cache.values.reduce(0) { $0 + $1.items.count }
        while total > maxCachedRows, cache.count > 1,
              let oldest = cache.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            total -= oldest.value.items.count
            cache.removeValue(forKey: oldest.key)
        }
    }

    // MARK: Library and group changes

    private func libraryDidChange(_ new: [Track]) {
        let old = library
        library = new
        var structural = old.count != new.count
        if !structural {
            for i in new.indices where old[i].id != new[i].id {
                structural = true
                break
            }
        }
        if structural {
            resetCaches()
            if let currentRequest { request(currentRequest, force: true) }
            return
        }

        var changedIds = Set<Int>()
        var changedFields: TrackFields = []
        for i in new.indices {
            let fields = TrackFields.changed(from: old[i], to: new[i])
            if !fields.isEmpty, let id = new[i].id {
                changedIds.insert(id)
                changedFields.formUnion(fields)
            }
        }
        guard !changedIds.isEmpty else { return }
        contentVersion &+= 1

        ranks = ranks.filter { $0.key.fields.isDisjoint(with: changedFields) }
        if !changedFields.isDisjoint(with: .searchable) { searchMemo = nil }
        let currentKey = currentRequest.map(cacheKey(for:))
        var currentInvalidated = false
        cache = cache.filter { key, entry in
            let stale = !entry.fields.isDisjoint(with: changedFields)
            if stale, key == currentKey { currentInvalidated = true }
            return !stale
        }

        // Current values on screen now (cheap: only changed rows are rebuilt).
        if rows.contains(where: { $0.track.id.map(changedIds.contains) ?? false }) {
            rows = rematerialize(rows, only: changedIds)
        }
        if let currentKey, var entry = cache[currentKey], rowsViewKey == currentRequest?.viewKey {
            entry.items = rows
            entry.contentVersion = contentVersion
            cache[currentKey] = entry
        }
        if currentInvalidated, let currentRequest {
            request(currentRequest, force: true)
        }
    }

    private func groupsDidChange(_ groups: [TrackGroup]) {
        let signature = Self.signature(of: groups)
        guard signature != groupsSignature else { return }
        groupsSignature = signature
        // Entries for the old groups can no longer be hit.
        cache = cache.filter { $0.key.groupsSignature == signature }
        // Recomputed off the main actor from the new groups.
        if let currentRequest { request(currentRequest, force: true) }
    }

    private static func signature(of groups: [TrackGroup]) -> Int {
        var hasher = Hasher()
        hasher.combine(groups.count)
        for group in groups {
            hasher.combine(group.id)
            hasher.combine(group.mainTrackId)
            hasher.combine(group.trackIds)
            hasher.combine(group.isExpanded)
        }
        return hasher.finalize()
    }

    // MARK: Row content

    /// Same rows, current track values.
    private func rematerialize(_ items: [TrackDisplayItem], only changed: Set<Int>? = nil) -> [TrackDisplayItem] {
        guard let collectionService else { return items }
        let groupsById = Dictionary((trackGroupService?.groups ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func fresh(_ track: Track) -> Track {
            guard let id = track.id else { return track }
            if let changed, !changed.contains(id) { return track }
            return collectionService.track(id: id) ?? track
        }
        return items.map { item in
            switch item {
            case .individual(let track):
                return .individual(fresh(track))
            case .groupMember(let track, let groupId):
                return .groupMember(fresh(track), groupId: groupId)
            case .container(let grouped):
                let group = groupsById[grouped.group.id] ?? grouped.group
                return .container(GroupedTrack(group: group, mainTrack: fresh(grouped.mainTrack),
                                               allTracks: grouped.allTracks.map(fresh)))
            }
        }
    }
}

import Foundation
import Combine
import SwiftUI

/// A unified metadata manager that provides a single source of truth for track updates
/// Eliminates race conditions and provides optimistic UI updates
@MainActor
class TrackMetadataManager: ObservableObject {
    // MARK: - Properties
    @Published private(set) var isUpdating = false
    private var _tracks: [Track] = []
    private var tracksById: [Int: Track] = [:]
    /// Position of each track in `_tracks` (single-track patches without a scan).
    private var trackIndexById: [Int: Int] = [:]
    private(set) var tracks: [Track] {
        get { _tracks }
        set {
            _tracks = newValue
            rebuildTrackIndex()
            objectWillChange.send()
        }
    }
    
    private let collectionService: CollectionService
    private var cancellables = Set<AnyCancellable>()
    
    // Public accessor for collection service
    var collectionServiceAccess: CollectionService {
        return collectionService
    }
    
    // Optimistic UI state for immediate feedback
    private var optimisticChanges: [Int: TrackChanges] = [:]
    
    // Debounced batch updates to prevent excessive database writes
    private var pendingUpdates: [Int: TrackChanges] = [:]
    /// Tracks whose tag or rating write has started and not finished.
    private var savingTagsOrRating: Set<Int> = []
    /// Metadata saves in progress per track.
    private var savingMetadata: [Int: Int] = [:]
    private var updateTimer: Timer?
    private let updateDebounceInterval: TimeInterval = 0.5
    
    // MARK: - Initialization
    init(collectionService: CollectionService) {
        self.collectionService = collectionService
        setupBindings()
    }
    
    private func setupBindings() {
        // Single subscription to collection service tracks
        collectionService.tracksPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newTracks in
                self?.handleTracksUpdate(newTracks)
            }
            .store(in: &cancellables)

        collectionService.waveformDidUpdate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let self, update.generation == self.collectionService.collectionGeneration else { return }
                self.patchTrackWaveform(trackId: update.trackId, bins: update.bins)
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Track Access
    func getTrack(id: Int) -> Track? {
        guard let track = tracksById[id] else {
            return nil
        }
        
        // Apply optimistic changes if any
        if let changes = optimisticChanges[id] {
            return applyChanges(to: track, changes: changes)
        }
        
        return track
    }
    
    func getTracks(ids: [Int]) -> [Track] {
        return ids.compactMap { getTrack(id: $0) }
    }
    
    func getAllTracks() -> [Track] {
        return tracks.map { track in
            if let changes = optimisticChanges[track.id ?? -1] {
                return applyChanges(to: track, changes: changes)
            }
            return track
        }
    }
    
    // MARK: - Tag Operations
    func addTag(to trackIds: [Int], tag: String) {
        print("[TrackMetadataManager] Adding tag '\(tag)' to tracks: \(trackIds)")
        
        // Apply optimistic changes immediately for UI responsiveness
        for trackId in trackIds {
            var changes = optimisticChanges[trackId] ?? TrackChanges()
            changes.addedTags.insert(tag)
            changes.removedTags.remove(tag) // In case it was being removed
            optimisticChanges[trackId] = changes
            
            // Queue for batch update
            pendingUpdates[trackId] = changes
        }
        
        // Trigger UI update
        objectWillChange.send()
        
        // Schedule database update
        scheduleUpdate()
    }
    
    func removeTag(from trackIds: [Int], tag: String) {
        print("[TrackMetadataManager] Removing tag '\(tag)' from tracks: \(trackIds)")
        
        // Apply optimistic changes immediately
        for trackId in trackIds {
            var changes = optimisticChanges[trackId] ?? TrackChanges()
            changes.removedTags.insert(tag)
            changes.addedTags.remove(tag) // In case it was being added
            optimisticChanges[trackId] = changes
            
            // Queue for batch update
            pendingUpdates[trackId] = changes
        }
        
        // Trigger UI update
        objectWillChange.send()
        
        // Schedule database update
        scheduleUpdate()
    }
    
    func setTags(for trackId: Int, tags: [String]) {
        print("[TrackMetadataManager] Setting tags for track \(trackId): \(tags)")
        
        guard let currentTrack = tracksById[trackId] else {
            print("[TrackMetadataManager] Track \(trackId) not found")
            return
        }
        
        let currentTags = Set(currentTrack.generalTags)
        let newTags = Set(tags)
        
        var changes = TrackChanges()
        changes.addedTags = newTags.subtracting(currentTags)
        changes.removedTags = currentTags.subtracting(newTags)
        
        optimisticChanges[trackId] = changes
        pendingUpdates[trackId] = changes
        
        // Trigger UI update
        objectWillChange.send()
        
        // Schedule database update
        scheduleUpdate()
    }
    
    func updateRating(for trackId: Int, rating: Int) {
        print("[TrackMetadataManager] Updating rating for track \(trackId): \(rating)")
        
        var changes = optimisticChanges[trackId] ?? TrackChanges()
        changes.newRating = rating
        optimisticChanges[trackId] = changes
        pendingUpdates[trackId] = changes
        
        // Trigger UI update
        objectWillChange.send()
        
        // Schedule database update
        scheduleUpdate()
    }
    
    func updateTrackMetadata(trackId: Int, updates: [String: Any]) async throws {
        try await updateTracksMetadata(trackIds: [trackId], updates: updates)
    }

    /// Saves the same `updates` to every track in `trackIds` (one database transaction, one
    /// track-list publish). A changed title first renames each local track's file.
    /// See `CollectionService.updateTracksMetadata` for the keys and how to clear a field.
    func updateTracksMetadata(trackIds: [Int], updates: [String: Any]) async throws {
        guard !trackIds.isEmpty, !updates.isEmpty else { return }
        print("[TrackMetadataManager] Updating metadata for \(trackIds.count) track(s) with updates: \(updates)")

        // Optimistic state, shown at once and kept until the tracks carry the new values.
        for trackId in trackIds {
            var changes = optimisticChanges[trackId] ?? TrackChanges()
            changes.metadataUpdates.merge(updates) { _, new in new }
            optimisticChanges[trackId] = changes
            savingMetadata[trackId, default: 0] += 1
        }
        objectWillChange.send()

        defer {
            for trackId in trackIds {
                let remaining = (savingMetadata[trackId] ?? 1) - 1
                savingMetadata[trackId] = remaining > 0 ? remaining : nil
            }
            dropSettledChanges(for: trackIds, onlyIfShown: true)
            objectWillChange.send()
        }

        do {
            if let newTitle = updates["title"] as? String {
                for trackId in trackIds {
                    guard let track = tracksById[trackId], track.title != newTitle, !track.isUrl else { continue }
                    print("[TrackMetadataManager] Title changed for track \(trackId), renaming file: '\(track.title)' -> '\(newTitle)'")
                    try await collectionService.renameFileForTrack(trackId: trackId, newTitle: newTitle)
                }
            }
            // Renamed tracks already have their title; writing it again is harmless.
            try await collectionService.updateTracksMetadata(trackIds: trackIds, updates: updates)
        } catch {
            print("[TrackMetadataManager] Failed to update metadata: \(error)")
            // Revert to the stored values (pending tag or rating edits stay).
            for trackId in trackIds {
                optimisticChanges[trackId]?.metadataUpdates = [:]
                if optimisticChanges[trackId]?.isEmpty == true {
                    optimisticChanges.removeValue(forKey: trackId)
                }
            }
            throw error
        }
    }

    // MARK: - Private Methods
    private func handleTracksUpdate(_ newTracks: [Track]) {
        print("[TrackMetadataManager] Received tracks update: \(newTracks.count) tracks")
        
        // Check if tracks actually changed to prevent unnecessary UI updates
        let tracksChanged = tracks != newTracks
        if !tracksChanged {
            print("[TrackMetadataManager] Tracks unchanged, skipping UI update")
            return
        }
        
        // Update base tracks
        tracks = newTracks
        
        // Drop optimistic state the tracks now show, or that no save will bring. An edit
        // still being saved stays, so an unrelated update does not flash the old value.
        dropSettledChanges(for: Array(optimisticChanges.keys))
        
        // Trigger UI update only if tracks actually changed
        objectWillChange.send()
    }

    private func isSaving(_ trackId: Int) -> Bool {
        pendingUpdates[trackId] != nil || savingTagsOrRating.contains(trackId) || savingMetadata[trackId] != nil
    }

    /// Removes the optimistic changes of `trackIds` that the tracks already show, or (unless
    /// `onlyIfShown`) that are no longer being saved. A save that just finished passes
    /// `onlyIfShown`: its new tracks may arrive a moment later, and dropping the edit before
    /// they do would flash the old value.
    private func dropSettledChanges(for trackIds: [Int], onlyIfShown: Bool = false) {
        for trackId in trackIds {
            guard let changes = optimisticChanges[trackId] else { continue }
            let shown = tracksById[trackId].map { applyChanges(to: $0, changes: changes) == $0 } ?? true
            if shown || (!onlyIfShown && !isSaving(trackId)) {
                optimisticChanges.removeValue(forKey: trackId)
            }
        }
    }

    /// Apply a completed waveform without publishing the full track list (avoids table rebuilds).
    private func patchTrackWaveform(trackId: Int, bins: [Double]) {
        guard let index = trackIndexById[trackId], _tracks.indices.contains(index), _tracks[index].id == trackId else { return }
        let status: WaveformStatus = bins.isEmpty ? .empty : .ready
        let updated = _tracks[index].withWaveformStatus(status)
        _tracks[index] = updated
        tracksById[trackId] = updated
    }

    private func rebuildTrackIndex() {
        var index: [Int: Track] = [:]
        var positions: [Int: Int] = [:]
        index.reserveCapacity(_tracks.count)
        positions.reserveCapacity(_tracks.count)
        for (position, track) in _tracks.enumerated() {
            if let id = track.id {
                index[id] = track
                positions[id] = position
            }
        }
        tracksById = index
        trackIndexById = positions
    }
    
    private func scheduleUpdate() {
        // Cancel existing timer
        updateTimer?.invalidate()
        
        // Set new timer for debounced updates
        updateTimer = Timer.scheduledTimer(withTimeInterval: updateDebounceInterval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                await self?.executePendingUpdates()
            }
        }
    }
    
    private func executePendingUpdates() async {
        guard !pendingUpdates.isEmpty else { return }
        
        print("[TrackMetadataManager] Executing \(pendingUpdates.count) pending updates")
        isUpdating = true
        
        let updates = pendingUpdates
        pendingUpdates.removeAll()
        savingTagsOrRating.formUnion(updates.keys)
        defer {
            savingTagsOrRating.subtract(updates.keys)
            dropSettledChanges(for: Array(updates.keys), onlyIfShown: true)
            objectWillChange.send()
        }
        
        do {
            // Group updates by type for efficient batch processing
            var tagUpdates: [Int: [String]] = [:]
            var ratingUpdates: [Int: Int] = [:]
            
            for (trackId, changes) in updates {
                guard let track = tracksById[trackId] else { continue }
                
                // Calculate final tag state
                var finalTags = Set(track.generalTags)
                finalTags.formUnion(changes.addedTags)
                finalTags.subtract(changes.removedTags)
                tagUpdates[trackId] = Array(finalTags).sorted { $0.lowercased() < $1.lowercased() }
                
                // Rating updates
                if let newRating = changes.newRating {
                    ratingUpdates[trackId] = newRating
                }
            }
            
            // Execute batch updates
            for (trackId, tags) in tagUpdates {
                try await collectionService.setTagsForTrack(trackId: trackId, newTags: tags)
            }
            
            for (trackId, rating) in ratingUpdates {
                try await collectionService.updateTrackRating(trackId: trackId, newRating: rating)
            }
            
            print("[TrackMetadataManager] Successfully executed all updates")
            
        } catch {
            print("[TrackMetadataManager] Error executing updates: \(error)")
            
            // On error, clear optimistic changes to revert to actual state
            for trackId in updates.keys {
                optimisticChanges.removeValue(forKey: trackId)
            }
            objectWillChange.send()
        }
        
        isUpdating = false
    }
    
    private func applyChanges(to track: Track, changes: TrackChanges) -> Track {
        var updates = changes.metadataUpdates
        if let rating = changes.newRating {
            updates["rating"] = rating
        }
        // Tags set by a metadata edit win over added and removed ones.
        if updates["generalTags"] == nil, !changes.addedTags.isEmpty || !changes.removedTags.isEmpty {
            let current = Set(track.generalTags)
            let tags = current.union(changes.addedTags).subtracting(changes.removedTags)
            if tags != current {
                updates["generalTags"] = Array(tags).sorted { $0.lowercased() < $1.lowercased() }
            }
        }
        return updates.isEmpty ? track : track.withUpdates(updates)
    }
}

// MARK: - Supporting Types
private struct TrackChanges {
    var addedTags: Set<String> = []
    var removedTags: Set<String> = []
    var newRating: Int?
    var metadataUpdates: [String: Any] = [:]

    var isEmpty: Bool {
        addedTags.isEmpty && removedTags.isEmpty && newRating == nil && metadataUpdates.isEmpty
    }
}

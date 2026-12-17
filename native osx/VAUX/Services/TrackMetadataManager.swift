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
        print("[TrackMetadataManager] Updating metadata for track \(trackId) with updates: \(updates)")
        
        // Check if title is being updated and handle file renaming
        if let newTitle = updates["title"] as? String,
           let currentTrack = tracksById[trackId],
           newTitle != currentTrack.title,
           !currentTrack.isUrl {
            
            print("[TrackMetadataManager] Title changed for track \(trackId), will rename file: '\(currentTrack.title)' -> '\(newTitle)'")
            
            // Apply optimistic changes immediately
            var changes = optimisticChanges[trackId] ?? TrackChanges()
            changes.metadataUpdates.merge(updates) { _, new in new }
            optimisticChanges[trackId] = changes
            
            // Trigger UI update
            objectWillChange.send()
            
            // First rename the file (this handles title, path, and file metadata)
            do {
                try await collectionService.renameFileForTrack(trackId: trackId, newTitle: newTitle)
                print("[TrackMetadataManager] Successfully renamed file for track \(trackId)")
                
                // Now update any remaining metadata (excluding title since it's already updated via file rename)
                var metadataUpdates = updates
                metadataUpdates.removeValue(forKey: "title")
                
                if !metadataUpdates.isEmpty {
                    try await collectionService.updateTrackMetadata(trackId: trackId, updates: metadataUpdates)
                    print("[TrackMetadataManager] Successfully updated remaining metadata for track \(trackId)")
                }
                
                // Clear optimistic changes after successful completion
                optimisticChanges.removeValue(forKey: trackId)
                objectWillChange.send()
                
            } catch {
                print("[TrackMetadataManager] Failed to rename file or update metadata for track \(trackId): \(error)")
                // Clear optimistic changes on error
                optimisticChanges.removeValue(forKey: trackId)
                objectWillChange.send()
                throw error
            }
        } else {
            // Apply optimistic changes immediately
            var changes = optimisticChanges[trackId] ?? TrackChanges()
            changes.metadataUpdates.merge(updates) { _, new in new }
            optimisticChanges[trackId] = changes
            
            // Trigger UI update
            objectWillChange.send()
            
            // Execute update immediately for metadata changes
            try await collectionService.updateTrackMetadata(trackId: trackId, updates: updates)
            
            // Clear optimistic changes after successful completion
            optimisticChanges.removeValue(forKey: trackId)
            objectWillChange.send()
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
        
        // Clear optimistic changes for tracks that have been successfully updated
        // This prevents stale optimistic state from persisting
        let updatedTrackIds = Set(newTracks.compactMap { $0.id })
        optimisticChanges = optimisticChanges.filter { !updatedTrackIds.contains($0.key) }
        
        // Trigger UI update only if tracks actually changed
        objectWillChange.send()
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
        var newTags = Set(track.generalTags)
        newTags.formUnion(changes.addedTags)
        newTags.subtract(changes.removedTags)
        
        let finalTags = Array(newTags).sorted { $0.lowercased() < $1.lowercased() }
        let finalRating = changes.newRating ?? track.rating
        
        // Apply metadata updates
        let updatedTitle = changes.metadataUpdates["title"] as? String ?? track.title
        let updatedArtist = changes.metadataUpdates["artist"] as? String ?? track.artist
        let updatedAlbum = changes.metadataUpdates["album"] as? String ?? track.album
        let updatedAlbumArtist = changes.metadataUpdates["albumArtist"] as? String ?? track.albumArtist
        let updatedComposer = changes.metadataUpdates["composer"] as? String ?? track.composer
        let updatedGenre = changes.metadataUpdates["genre"] as? String ?? track.genre
        let updatedYear = changes.metadataUpdates["year"] as? Int ?? track.year
        let updatedTrackNumber = changes.metadataUpdates["trackNumber"] as? Int ?? track.trackNumber
        let updatedDiscNumber = changes.metadataUpdates["discNumber"] as? Int ?? track.discNumber
        let updatedBpm = changes.metadataUpdates["bpm"] as? Int ?? track.bpm
        let updatedComment = changes.metadataUpdates["comment"] as? String ?? track.comment
        let updatedGeneralTags = changes.metadataUpdates["generalTags"] as? [String] ?? finalTags
        
        return Track(
            id: track.id,
            title: updatedTitle,
            artist: updatedArtist,
            album: updatedAlbum,
            albumArtist: updatedAlbumArtist,
            composer: updatedComposer,
            genre: updatedGenre,
            year: updatedYear,
            trackNumber: updatedTrackNumber,
            discNumber: updatedDiscNumber,
            bpm: updatedBpm,
            path: track.path,
            isUrl: track.isUrl,
            duration: track.duration,
            timeMarkers: track.timeMarkers,
            waveformStatus: track.waveformStatus,
            rating: finalRating,
            comment: updatedComment,
            generalTags: updatedGeneralTags
        )
    }
}

// MARK: - Supporting Types
private struct TrackChanges {
    var addedTags: Set<String> = []
    var removedTags: Set<String> = []
    var newRating: Int?
    var metadataUpdates: [String: Any] = [:]
}

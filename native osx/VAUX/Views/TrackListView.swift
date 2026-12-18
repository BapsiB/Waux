import SwiftUI
import UniformTypeIdentifiers
import AppKit
import Combine

/// Finds the track list's `NSTableView`, skipping SwiftUI `List` outline table views.
fileprivate func findTrackListNSTableView(in view: NSView?) -> NSTableView? {
    guard let view = view else { return nil }
    if let tableView = view as? NSTableView {
        let className = String(describing: type(of: tableView))
        if className.contains("ListCore") {
            // Keep searching for the actual Table-backed view.
        } else {
            return tableView
        }
    }
    for subview in view.subviews {
        if let found = findTrackListNSTableView(in: subview) { return found }
    }
    return nil
}

enum TrackColumn: String, CaseIterable, Hashable {
    case id
    case title
    case artist
    case album
    case albumArtist
    case composer
    case genre
    case year
    case trackNumber
    case discNumber
    case bpm
    case path
    case isUrl
    case duration
    case timeMarkers
    case waveformData
    case rating
    case comment
    case generalTags
    case type
    case dateAdded
    
    var displayName: String {
        switch self {
        case .id: return "ID"
        case .title: return "Title"
        case .artist: return "Artist"
        case .album: return "Album"
        case .albumArtist: return "Album Artist"
        case .composer: return "Composer"
        case .genre: return "Genre"
        case .year: return "Year"
        case .trackNumber: return "Track #"
        case .discNumber: return "Disc #"
        case .bpm: return "BPM"
        case .path: return "Path"
        case .isUrl: return "URL?"
        case .duration: return "Duration"
        case .timeMarkers: return "Markers"
        case .waveformData: return "Waveform"
        case .rating: return "Rating"
        case .comment: return "Comment"
        case .generalTags: return "Tags"
        case .type: return "Type"
        case .dateAdded: return "Date Added"
        }
    }

    /// Columns of the main track table (`TrackNSTable`), in their default order.
    static let trackListTableColumns: [TrackColumn] = [
        .waveformData, .title, .artist, .album, .duration, .rating, .dateAdded, .generalTags, .type,
    ]
}

struct TrackListView: View {
    @ObservedObject var collectionService: CollectionService
    /// Not observed on purpose: this body never reads playback state, and observing it
    /// would re-evaluate the whole view (including `filteredTrackIds`) on every playback
    /// progress tick. `TrackTable` holds its own `@ObservedObject` reference for the UI.
    let audioService: AudioService
    let tracksFilter: [Track]? // If provided, only show these tracks; otherwise show all tracks
    @ObservedObject var searchService: SearchService
    @ObservedObject var playlistService: PlaylistService
    /// When set, delete/backspace removes tracks from this playlist only (no trash confirmation).
    let loadedPlaylistId: String?
    let onPlaylistTracksChanged: (() -> Void)?
    /// When set, adds “Open in Playlist” to the track context menu and loads the chosen playlist in the sidebar.
    let onNavigateToPlaylist: ((Playlist) -> Void)?
    @Binding var isImportingNewFolder: Bool
    let initialLoadComplete: Bool
    @EnvironmentObject var waveformServiceHolder: WaveformServiceHolder
    @StateObject private var metadataManager: TrackMetadataManager
    @ObservedObject var trackGroupService: TrackGroupService
    /// Rows per view, computed off the main actor and cached (owned by `MainContentArea`).
    @ObservedObject var rowsModel: TrackListRowsModel
    /// Identifies what is shown (library, a playlist, a playlist folder) for the row cache
    /// and the per-view selection and scroll position.
    let viewKey: String
    @State private var sortOrder = [KeyPathComparator(\TrackDisplayItem.track.title)]
    @State private var selectedDisplayItems = Set<TrackDisplayItem.ID>()
    @State private var tableLocator = TrackTableLocator()
    /// False until this list has shown rows of its own view. `rowsModel` outlives the list, so a
    /// new list (e.g. back from the folder layout) would first mount the previous view's rows —
    /// possibly the whole library — and then shrink them, which is slow in SwiftUI's `Table`.
    @State private var showsOwnRows = false
    @State private var showingRatingError = false
    @State private var ratingErrorMessage = ""
    private static let defaultVisibleTrackColumns: Set<TrackColumn> = [.waveformData, .title, .artist, .album, .duration, .rating, .generalTags, .type, .dateAdded]
    
    @State private var visibleColumns: Set<TrackColumn> = Self.defaultVisibleTrackColumns
    @State private var showTagEditor = false
    @State private var showMetadataEditor = false
    @State private var columnWidths: [TrackColumn: CGFloat] = [:]
    @State private var hasLoadedPreferences = false
    @State private var showDatabaseRepair = false
    @State private var corruptedTracks: [(id: Int, title: String, issues: [String])] = []
    @State private var isScanningDatabase = false
    @State private var showDeleteConfirmation = false
    @State private var tracksToDelete: [Track] = []
    @FocusState private var isTextFieldFocused: Bool
    private let visibleColumnsDefaultsKey = "TrackListView.visibleColumns"
    private let columnWidthsDefaultsKey = "TrackListView.columnWidths"
    
    init(
        collectionService: CollectionService,
        audioService: AudioService,
        tracksFilter: [Track]? = nil,
        searchService: SearchService,
        playlistService: PlaylistService,
        trackGroupService: TrackGroupService,
        rowsModel: TrackListRowsModel,
        viewKey: String? = nil,
        loadedPlaylistId: String? = nil,
        onPlaylistTracksChanged: (() -> Void)? = nil,
        onNavigateToPlaylist: ((Playlist) -> Void)? = nil,
        isImportingNewFolder: Binding<Bool> = .constant(false),
        initialLoadComplete: Bool = false
    ) {
        self.collectionService = collectionService
        self.audioService = audioService
        self.tracksFilter = tracksFilter
        self.searchService = searchService
        self.playlistService = playlistService
        self._trackGroupService = ObservedObject(wrappedValue: trackGroupService)
        self._rowsModel = ObservedObject(wrappedValue: rowsModel)
        self.viewKey = viewKey ?? loadedPlaylistId ?? (tracksFilter == nil ? "library" : "filtered")
        self.loadedPlaylistId = loadedPlaylistId
        self.onPlaylistTracksChanged = onPlaylistTracksChanged
        self.onNavigateToPlaylist = onNavigateToPlaylist
        self._isImportingNewFolder = isImportingNewFolder
        self.initialLoadComplete = initialLoadComplete
        self._metadataManager = StateObject(wrappedValue: TrackMetadataManager(collectionService: collectionService))
    }
    

    
    /// Rows on screen (from `rowsModel`, which keeps them per view).
    private var displayItems: [TrackDisplayItem] {
        showsOwnRows || rowsModel.rowsViewKey == viewKey ? rowsModel.rows : []
    }

    /// What the rows are computed from. Building it is cheap (ids only); the work happens in
    /// `rowsModel`, off the main actor and only when this changes.
    private var rowsRequest: TrackListRowsModel.Request {
        TrackListRowsModel.Request(
            viewKey: viewKey,
            baseIds: tracksFilter?.compactMap(\.id),
            sortOrder: sortOrder,
            query: searchService.query
        )
    }

    /// Recomputes the current rows (after group edits; the model also follows group changes).
    private func updateDisplayItems() {
        if let request = rowsModel.currentRequest {
            rowsModel.request(request, force: true)
        }
    }

    /// Leaving the view on screen: keep its selection and scroll position.
    private func saveViewState() {
        guard let shownKey = rowsModel.rowsViewKey else { return }
        var state = TrackListRowsModel.ViewState(selection: selectedDisplayItems)
        if let table = tableLocator.tableView, let clip = table.enclosingScrollView?.contentView, table.numberOfRows > 0 {
            // Top edge below the header (which sits in the clip view's top inset).
            let topY = clip.bounds.minY + clip.contentInsets.top
            let top = table.row(at: NSPoint(x: 0, y: max(0, topY)))
            if top >= 0, top < displayItems.count {
                state.topRowId = displayItems[top].id
                state.topRowIndex = top
                state.topRowOffset = topY - table.rect(ofRow: top).minY
            }
        }
        rowsModel.saveViewState(state, for: shownKey)
    }

    /// Rows of another view arrived: bring back its selection and scroll position.
    private func restoreViewState() {
        guard let shownKey = rowsModel.rowsViewKey else { return }
        let state = rowsModel.viewState(for: shownKey)
        let rows = displayItems
        // Only the saved rows are looked up (row ids are built strings: a 50k-row pass costs
        // ~20 ms). A revisit usually has the same rows, so the saved index is checked first.
        selectedDisplayItems = Self.rowsPresent(state.selection, in: rows)
        let topRow: Int? = state.topRowId.flatMap { id in
            if let index = state.topRowIndex, index < rows.count, rows[index].id == id { return index }
            return rows.firstIndex { $0.id == id }
        }
        let offset = state.topRowOffset
        // After SwiftUI has handed the new rows to the table.
        DispatchQueue.main.async { [tableLocator] in
            guard let table = tableLocator.tableView, let clip = table.enclosingScrollView?.contentView else { return }
            var topY: CGFloat = 0
            if let topRow, topRow < table.numberOfRows {
                topY = table.rect(ofRow: topRow).minY + offset
            }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: topY - clip.contentInsets.top))
            table.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// The ids of `ids` that are rows of `rows` (stops once all are found).
    private static func rowsPresent(_ ids: Set<TrackDisplayItem.ID>, in rows: [TrackDisplayItem]) -> Set<TrackDisplayItem.ID> {
        guard !ids.isEmpty else { return [] }
        var found = Set<TrackDisplayItem.ID>()
        for row in rows {
            let id = row.id
            if ids.contains(id) {
                found.insert(id)
                if found.count == ids.count { break }
            }
        }
        return found
    }

    private func handleGroupToggle(_ groupId: String) {
        // Groups are observed by `rowsModel`, which recomputes the rows off the main actor.
        trackGroupService.toggleGroupExpansion(groupId: groupId)
    }
    
    private func scrollToCurrentTrack() {
        guard let currentTrack = audioService.currentTrack else { return }
        guard let row = displayItems.firstIndex(where: { $0.track.id == currentTrack.id }) else {
            print("🎯 [TrackListView] Current track not found in display items: \(currentTrack.title)")
            return
        }
        let displayItem = displayItems[row]
        selectedDisplayItems = [displayItem.id]
        print("🎯 [TrackListView] Selected current track: \(currentTrack.title)")
        
        DispatchQueue.main.async {
            let window = NSApp.keyWindow ?? NSApp.mainWindow
            guard let tableView = findTrackListNSTableView(in: window?.contentView) else { return }
            tableView.scrollRowToVisible(row)
        }
    }
    
    var body: some View {
        // No list work here: rows come from `rowsModel` (cached per view, computed off the
        // main actor when they change).
        let items = displayItems
        let request = rowsRequest
        TrackNSTable(
            displayItems: items,
            selectedTracks: $selectedDisplayItems,
            sortOrder: $sortOrder,
            visibleColumns: $visibleColumns,
            columnWidths: $columnWidths,
            isTextFieldFocused: Binding(
                get: { isTextFieldFocused },
                set: { isTextFieldFocused = $0 }
            ),
            groups: trackGroupService.groups,
            audioService: audioService,
            metadataManager: metadataManager,
            waveformServiceHolder: waveformServiceHolder,
            collectionService: collectionService,
            locator: tableLocator,
            onKeyPressBackspace: {
                initiateDeleteSelectedTracks()
            },
            onKeyPressSpace: {
                audioService.togglePlayPause()
            },
            onColumnWidthChange: saveColumnWidths,
            onGroupToggle: handleGroupToggle,
            onRowDoubleClick: { track in
                Task {
                    _ = await audioService.loadTrack(track)
                    audioService.play()
                }
            },
            rowMenu: makeTrackContextMenu(selection:),
            columnMenu: makeColumnMenu
        )
        .overlay(alignment: .topTrailing) {
            if rowsModel.showsProgress {
                ProgressView()
                    .controlSize(.small)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .background(
            TableSelectionHandler(
                selectedDisplayItems: $selectedDisplayItems,
                displayItems: items,
                locator: tableLocator,
                onKeyPressA: {
                    selectedDisplayItems = Set(displayItems.map { $0.id })
                },
                onKeyPressBackspace: {
                    initiateDeleteSelectedTracks()
                },
                onGoToCurrentTrack: {
                    scrollToCurrentTrack()
                }
            )
        )
        .alert("Error", isPresented: $showingRatingError) {
            Button("OK") { }
        } message: {
            Text(ratingErrorMessage)
        }
        .sheet(isPresented: $showTagEditor) {
            let selectedTrackIds = getSelectedTrackIdsForMetadataEditing()
            
            TagEditorView(
                metadataManager: metadataManager,
                collectionService: collectionService,
                trackIds: selectedTrackIds
            )
        }
        .sheet(isPresented: $showMetadataEditor) {
            let selectedTrackIds = getSelectedTrackIdsForMetadataEditing()
            
            MetadataEditorView(
                metadataManager: metadataManager,
                collectionService: collectionService,
                trackIds: selectedTrackIds
            )
        }
        .alert("Delete Tracks", isPresented: $showDeleteConfirmation) {
            Button("Cancel", role: .cancel) {
                tracksToDelete = []
            }
            Button("Delete", role: .destructive) {
                deleteSelectedTracks()
            }
        } message: {
            let count = tracksToDelete.count
            if count == 1 {
                Text("Delete '\(tracksToDelete.first?.title ?? "this track")'? The file will be moved to trash.")
            } else {
                Text("Delete \(count) tracks? The files will be moved to trash.")
            }
        }
        .onAppear {
            // Set up auto-play callback for AudioService
            audioService.setNextTrackCallback { [self] in
                self.getNextTrackForAutoPlay()
            }
            audioService.setPreviousTrackCallback { [self] in
                self.getPreviousTrackForAutoPlay()
            }
        }
        .onAppear(perform: loadPreferences)
        .onChange(of: visibleColumns) { _, _ in
            saveVisibleColumns()
        }
        .onChange(of: request) { oldRequest, newRequest in
            if oldRequest.viewKey != newRequest.viewKey {
                // The rows on screen belong to the view being left until the new ones arrive.
                saveViewState()
                selectedDisplayItems.removeAll()
            } else if oldRequest.query != newRequest.query {
                // Clear selection when search changes to avoid confusion
                selectedDisplayItems.removeAll()
            }
            rowsModel.request(newRequest)
        }
        .onChange(of: rowsModel.viewChangeCount) { _, _ in
            showsOwnRows = true
            restoreViewState()
        }
        .onReceive(rowsModel.$rows) { rows in
            // Rows load their waveforms as they appear, plus a short look-ahead in this order
            // (the store keeps a fixed budget instead of every track's samples).
            waveformServiceHolder.waveformStore.setRowOrder(rows.map { $0.track.id ?? -1 })
            // Keep only selected rows that still exist.
            if !selectedDisplayItems.isEmpty {
                let valid = Self.rowsPresent(selectedDisplayItems, in: rows)
                if valid.count != selectedDisplayItems.count { selectedDisplayItems = valid }
            }
        }
        .onAppear {
            rowsModel.attach(collectionService: collectionService, trackGroupService: trackGroupService)
            rowsModel.request(request)
            if rowsModel.rowsViewKey == request.viewKey {
                showsOwnRows = true
                restoreViewState()
            }
        }
        .onDisappear {
            saveViewState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("GoToCurrentTrack"))) { _ in
            scrollToCurrentTrack()
        }
    }
    
    // MARK: - Auto-play functionality
    
    /// Gets the next track for auto-play based on the current playing track
    /// Uses display items to respect group structure and visibility
    private func getNextTrackForAutoPlay() -> Track? {
        guard let currentTrack = audioService.currentTrack else { return nil }
        
        // Find current track in display items
        let playableTracks = displayItems.map { $0.track }
        guard let currentIndex = playableTracks.firstIndex(where: { $0.id == currentTrack.id }) else {
            return nil
        }
        
        let nextIndex = currentIndex + 1
        guard nextIndex < playableTracks.count else {
            // Reached end of list, could loop back to beginning if desired
            // For now, return nil to stop playback
            return nil
        }
        
        let nextTrack = playableTracks[nextIndex]
        print("🔍 [TrackListView] Auto-play: Current track '\(currentTrack.title)' at index \(currentIndex), next track '\(nextTrack.title)' at index \(nextIndex)")
        return nextTrack
    }
    
    /// Gets the previous track for auto-play based on the current playing track
    /// Uses display items to respect group structure and visibility
    private func getPreviousTrackForAutoPlay() -> Track? {
        guard let currentTrack = audioService.currentTrack else { return nil }
        
        // Find current track in display items
        let playableTracks = displayItems.map { $0.track }
        guard let currentIndex = playableTracks.firstIndex(where: { $0.id == currentTrack.id }) else {
            return nil
        }
        
        let previousIndex = currentIndex - 1
        guard previousIndex >= 0 else {
            // Reached beginning of list, could loop back to end if desired
            // For now, return nil to stop playback
            return nil
        }
        
        let previousTrack = playableTracks[previousIndex]
        print("🔍 [TrackListView] Auto-play: Current track '\(currentTrack.title)' at index \(currentIndex), previous track '\(previousTrack.title)' at index \(previousIndex)")
        return previousTrack
    }
    
    // MARK: - Track Grouping Actions
    
    private func createGroupFromSelection(_ selectedItems: [TrackDisplayItem]) async {
        let trackIds = selectedItems.compactMap { $0.track.id }
        guard trackIds.count >= 2 else { 
            print("❌ Cannot create group: Need at least 2 tracks, got \(trackIds.count)")
            return 
        }
        
        // Validate that none of the selected tracks are already in groups
        let alreadyGroupedTracks = selectedItems.filter { item in
            guard let trackId = item.track.id else { return false }
            return trackGroupService.getGroupForTrack(trackId: trackId) != nil
        }
        
        if !alreadyGroupedTracks.isEmpty {
            let trackTitles = alreadyGroupedTracks.map { $0.track.title }.joined(separator: ", ")
            await MainActor.run {
                ratingErrorMessage = "Cannot group tracks that are already in groups: \(trackTitles)"
                showingRatingError = true
            }
            return
        }
        
        // Use first selected track as main track (automatic main track selection)
        let mainTrackId = trackIds.first!
        
        // Generate auto-generated group name based on main track
        let mainTrack = selectedItems.first { $0.track.id == mainTrackId }?.track
        let autoGeneratedName = generateGroupName(for: mainTrack)
        
        Task {
            do {
                let group = try await trackGroupService.createGroup(
                    trackIds: trackIds,
                    name: autoGeneratedName,
                    mainTrackId: mainTrackId
                )
                
                print("✅ Created group '\(group.displayName)' with \(group.trackCount) tracks")
                
                // Update display items to reflect the new group
                await MainActor.run {
                    updateDisplayItems()
                    selectedDisplayItems.removeAll()
                }
            } catch {
                print("❌ Failed to create group: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to create group: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }
    
    /// Generates an auto-generated group name based on the main track
    private func generateGroupName(for track: Track?) -> String {
        guard let track = track else {
            return "Track Group"
        }
        
        // Use track title as base, with fallback patterns
        let baseTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if baseTitle.isEmpty {
            return "Track Group"
        }
        
        // Remove common version indicators to create a cleaner group name
        let cleanTitle = baseTitle
            .replacingOccurrences(of: #"\s*\([^)]*remix[^)]*\)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*\([^)]*version[^)]*\)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*\([^)]*edit[^)]*\)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*\([^)]*live[^)]*\)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*-\s*(remix|version|edit|live).*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        let finalTitle = cleanTitle.isEmpty ? baseTitle : cleanTitle
        
        // Check if a group with this name already exists and add a number suffix if needed
        return ensureUniqueGroupName(finalTitle)
    }
    
    /// Ensures the group name is unique by adding a number suffix if needed
    private func ensureUniqueGroupName(_ baseName: String) -> String {
        let existingNames = Set(trackGroupService.groups.map { $0.name })
        
        if !existingNames.contains(baseName) {
            return baseName
        }
        
        // Find the next available number suffix
        var counter = 2
        while existingNames.contains("\(baseName) \(counter)") {
            counter += 1
        }
        
        return "\(baseName) \(counter)"
    }
    
    private func addTracksToExistingGroup(individualTracks: [TrackDisplayItem], containerTrack: TrackDisplayItem) {
        guard case .container(let groupedTrack) = containerTrack else { return }
        let trackIds = individualTracks.compactMap { $0.track.id }
        guard !trackIds.isEmpty else { return }
        
        Task {
            do {
                try await trackGroupService.addTracksToGroup(groupId: groupedTrack.group.id, trackIds: trackIds)
                print("✅ Added \(trackIds.count) tracks to group '\(groupedTrack.group.displayName)'")
                
                // Update display items to reflect the added tracks
                await MainActor.run {
                    updateDisplayItems()
                    selectedDisplayItems.removeAll()
                }
            } catch {
                print("❌ Failed to add tracks to group: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to add tracks to group: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }
    
    private func ungroupTracks(_ containerItem: TrackDisplayItem) {
        guard case .container(let groupedTrack) = containerItem else { return }
        
        Task {
            do {
                try await trackGroupService.deleteGroup(groupId: groupedTrack.group.id)
                print("✅ Ungrouped tracks from group '\(groupedTrack.group.displayName)'")
                
                // Update display items to reflect the ungrouped tracks
                await MainActor.run {
                    updateDisplayItems()
                    selectedDisplayItems.removeAll()
                }
            } catch {
                print("❌ Failed to ungroup tracks: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to ungroup tracks: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }
    
    private func setAsMainTrack(_ memberItem: TrackDisplayItem) {
        guard case .groupMember(let track, let groupId) = memberItem,
              let trackId = track.id else { return }
        
        Task {
            do {
                try await trackGroupService.setMainTrack(groupId: groupId, trackId: trackId)
                print("✅ Set track '\(track.title)' as main track for group")
                
                // Update display items to reflect the new main track
                await MainActor.run {
                    updateDisplayItems()
                }
            } catch {
                print("❌ Failed to set main track: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to set main track: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }
    
    private func removeTrackFromGroup(_ memberItem: TrackDisplayItem) {
        guard case .groupMember(let track, let groupId) = memberItem,
              let trackId = track.id else { return }
        
        Task {
            do {
                try await trackGroupService.removeTrackFromGroup(groupId: groupId, trackId: trackId)
                print("✅ Removed track '\(track.title)' from group")
                
                // Update display items to reflect the removed track
                await MainActor.run {
                    updateDisplayItems()
                    selectedDisplayItems.removeAll()
                }
            } catch {
                print("❌ Failed to remove track from group: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to remove track from group: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }

    
    // MARK: - Helper Functions
    
    /// Gets track IDs for metadata editing, handling container tracks properly
    /// For container tracks, returns the main track ID instead of the container
    private func getSelectedTrackIdsForMetadataEditing() -> [Int] {
        let selectedItems = displayItems.filter { selectedDisplayItems.contains($0.id) }
        var trackIds: [Int] = []
        var processedGroupIds: Set<String> = []
        
        for item in selectedItems {
            switch item {
            case .individual(let track):
                if let trackId = track.id {
                    trackIds.append(trackId)
                }
                
            case .container(let groupedTrack):
                // For container tracks, edit the main track
                if let mainTrackId = groupedTrack.mainTrack.id {
                    trackIds.append(mainTrackId)
                    processedGroupIds.insert(groupedTrack.group.id)
                }
                
            case .groupMember(let track, let groupId):
                // Only include group members if their container isn't already selected
                if !processedGroupIds.contains(groupId), let trackId = track.id {
                    trackIds.append(trackId)
                }
            }
        }
        
        return trackIds
    }
    
    private func initiateDeleteSelectedTracks() {
        let selectedTracksList = displayItems.filter { selectedDisplayItems.contains($0.id) }.map { $0.track }
        guard !selectedTracksList.isEmpty else { return }
        if loadedPlaylistId != nil {
            removeSelectedTracksFromPlaylist(tracks: selectedTracksList)
        } else {
            tracksToDelete = selectedTracksList
            showDeleteConfirmation = true
        }
    }
    
    private func removeSelectedTracksFromPlaylist(tracks: [Track]) {
        guard let playlistId = loadedPlaylistId else { return }
        var seenIds = Set<Int>()
        let uniqueTracks = tracks.filter { track in
            guard let id = track.id else { return false }
            return seenIds.insert(id).inserted
        }
        Task {
            do {
                for track in uniqueTracks {
                    guard let trackId = track.id else { continue }
                    try await playlistService.removeTrackFromPlaylist(playlistId: playlistId, trackId: trackId)
                }
                await MainActor.run {
                    selectedDisplayItems.removeAll()
                    onPlaylistTracksChanged?()
                }
            } catch {
                print("❌ Failed to remove tracks from playlist: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to remove from playlist: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }
    
    private func deleteSelectedTracks() {
        guard !tracksToDelete.isEmpty else { return }
        
        let tracksToDeleteCount = tracksToDelete.count
        
        Task {
            do {
                let deletedIds = tracksToDelete.compactMap(\.id)
                // Delete tracks from database and move files to trash
                for track in tracksToDelete {
                    if let trackId = track.id {
                        try collectionService.deleteTrackAndMoveToTrash(trackId)
                        print("✅ Successfully deleted track and moved to trash: \(track.title)")
                    }
                }
                
                await collectionService.removeTracksFromMemory(trackIds: deletedIds)
                playlistService.removeDeletedTrackIdsFromPlaylists(deletedIds)
                
                // Clear selection and tracks to delete
                await MainActor.run {
                    selectedDisplayItems.removeAll()
                    tracksToDelete.removeAll()
                }
                
                print("✅ Successfully deleted \(tracksToDeleteCount) tracks")
                
            } catch {
                print("❌ Failed to delete tracks: \(error)")
                await MainActor.run {
                    ratingErrorMessage = "Failed to delete tracks: \(error.localizedDescription)"
                    showingRatingError = true
                }
            }
        }
    }
    
    private func revealInFinder(track: Track) {
        let fileURL = URL(fileURLWithPath: track.path)
        NSWorkspace.shared.selectFile(fileURL.path, inFileViewerRootedAtPath: fileURL.deletingLastPathComponent().path)
    }
    
    private func refreshTrackData(track: Track) {
        guard let trackId = track.id else { return }
        
        Task {
            do {
                // Refresh the track data in the database (this will also update the track in memory)
                try await collectionService.refreshTrackData(trackId: trackId)
                print("✅ Successfully refreshed track data for: \(track.title)")
                
                // Trigger waveform analysis for the refreshed track
                await MainActor.run {
                    waveformServiceHolder.ensure(collectionService: collectionService)
                    // Create a track object with cleared waveform data to trigger analysis
                    let refreshedTrack = Track(
                        id: track.id,
                        title: track.title,
                        artist: track.artist,
                        album: track.album,
                        albumArtist: track.albumArtist,
                        composer: track.composer,
                        genre: track.genre,
                        year: track.year,
                        trackNumber: track.trackNumber,
                        discNumber: track.discNumber,
                        bpm: track.bpm,
                        path: track.path,
                        isUrl: track.isUrl,
                        duration: track.duration,
                        timeMarkers: track.timeMarkers,
                        waveformStatus: .missing,
                        rating: track.rating,
                        comment: track.comment,
                        generalTags: track.generalTags,
                        dateAdded: track.dateAdded
                    )
                    waveformServiceHolder.waveformStore.invalidate(trackId: trackId)
                    waveformServiceHolder.service?.analyzeIfMissing(refreshedTrack)
                    print("🔄 Triggered waveform analysis for refreshed track: \(track.title)")
                }
                
            } catch {
                print("❌ Failed to refresh track data for \(track.title): \(error)")
            }
        }
    }
    
    // MARK: - Context Menus

    /// Menu for the selected rows (the table selects a right-clicked row first).
    private func makeTrackContextMenu(selection: Set<TrackDisplayItem.ID>) -> NSMenu? {
        guard !selection.isEmpty else { return makeColumnMenu() }
        let selectedItems = displayItems.filter { selection.contains($0.id) }
        guard let first = selectedItems.first else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(ClosureMenuItem("Play") {
            Task {
                _ = await audioService.loadTrack(first.track)
                audioService.play()
            }
        })
        menu.addItem(ClosureMenuItem("Edit Tags…") { showTagEditor = true })
        menu.addItem(ClosureMenuItem("Edit Metadata…") { showMetadataEditor = true })
        if let onNavigateToPlaylist {
            let ids = selectedItems.compactMap(\.track.id)
            let playlists = playlistService.playlistsContainingAllTracks(trackIds: ids)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            if playlists.isEmpty {
                submenu.addItem(ClosureMenuItem("No playlists", enabled: false) {})
            } else {
                for playlist in playlists {
                    submenu.addItem(ClosureMenuItem(playlist.name) { onNavigateToPlaylist(playlist) })
                }
            }
            let item = NSMenuItem(title: "Open in Playlist", action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }

        let groupItems = trackGroupingMenuItems(selectedItems)
        if !groupItems.isEmpty {
            menu.addItem(.separator())
            groupItems.forEach(menu.addItem)
        }

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(loadedPlaylistId != nil ? "Remove from Playlist" : "Move to Trash") {
            initiateDeleteSelectedTracks()
        })
        if !first.track.isUrl {
            let track = first.track
            menu.addItem(ClosureMenuItem("Refresh Data…") { refreshTrackData(track: track) })
            menu.addItem(ClosureMenuItem("Reveal in Finder") { revealInFinder(track: track) })
        }
        return menu
    }

    /// Grouping actions that apply to the selected rows.
    private func trackGroupingMenuItems(_ selectedItems: [TrackDisplayItem]) -> [NSMenuItem] {
        let individualTracks = selectedItems.filter { $0.isIndividual }
        let containerTracks = selectedItems.filter { $0.isContainer }
        let groupMembers = selectedItems.filter { $0.isMember }
        var items: [NSMenuItem] = []

        // Several individual tracks: make a group of them.
        if individualTracks.count >= 2 && containerTracks.isEmpty && groupMembers.isEmpty {
            items.append(ClosureMenuItem("Group Tracks") {
                Task { await createGroupFromSelection(selectedItems) }
            })
        }
        // One group.
        if selectedItems.count == 1, let containerItem = selectedItems.first, containerItem.isContainer {
            items.append(ClosureMenuItem("Ungroup Tracks") { ungroupTracks(containerItem) })
        }
        // One group member.
        if selectedItems.count == 1, let memberItem = selectedItems.first, memberItem.isMember {
            items.append(ClosureMenuItem("Set as Main Track") { setAsMainTrack(memberItem) })
        }
        // Individual tracks and one group: add them to it.
        if individualTracks.count >= 1 && containerTracks.count == 1 && groupMembers.isEmpty, let container = containerTracks.first {
            items.append(ClosureMenuItem("Add to Group") {
                addTracksToExistingGroup(individualTracks: individualTracks, containerTrack: container)
            })
        }
        // One group member that is not the main track.
        if selectedItems.count == 1, let memberItem = selectedItems.first, memberItem.isMember,
           let groupId = memberItem.groupId,
           let group = trackGroupService.groups.first(where: { $0.id == groupId }),
           memberItem.track.id != group.mainTrackId {
            items.append(ClosureMenuItem("Remove from Group") { removeTrackFromGroup(memberItem) })
        }
        return items
    }

    /// Column visibility (header, or a right click below the rows).
    private func makeColumnMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for column in TrackColumn.trackListTableColumns {
            // Title and waveform are always shown.
            let fixed = column == .title || column == .waveformData
            let item = ClosureMenuItem(column.displayName, enabled: !fixed) {
                if visibleColumns.contains(column) {
                    if !fixed && visibleColumns.count > 2 { visibleColumns.remove(column) }
                } else {
                    visibleColumns.insert(column)
                }
            }
            item.state = visibleColumns.contains(column) || fixed ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Show All Columns") {
            visibleColumns = Set(TrackColumn.trackListTableColumns)
        })
        menu.addItem(ClosureMenuItem("Show Default Columns") {
            visibleColumns = Self.defaultVisibleTrackColumns
        })
        return menu
    }

    // MARK: - Cell Views
    
    @ViewBuilder
    private func titleCell(for track: Track) -> some View {
        VStack(alignment: .leading) {
            Text(track.title)
                .fontWeight(.medium)
            if !track.artist.isEmpty && track.artist != "Unknown" {
                Text(track.artist)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
    
    @ViewBuilder
    private func ratingCell(for track: Track) -> some View {
        if let trackId = track.id {
            InteractiveStarRating_New(
                trackId: trackId,
                rating: metadataManager.getTrack(id: trackId)?.rating ?? track.rating,
                metadataManager: metadataManager
            )
        }
    }
    
    @ViewBuilder
    private func typeCell(for track: Track) -> some View {
        HStack {
            Image(systemName: iconName(for: track.sourceType))
                .foregroundColor(color(for: track.sourceType))
            Text(track.sourceType.rawValue.capitalized)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
    
    // MARK: - Helper Methods
    
    private func iconName(for sourceType: TrackSource) -> String {
        switch sourceType {
        case .local:
            return "music.note"
        case .youtube:
            return "play.rectangle"
        case .url:
            return "link"
        }
    }
    
    private func color(for sourceType: TrackSource) -> Color {
        switch sourceType {
        case .local:
            return .blue
        case .youtube:
            return .red
        case .url:
            return .green
        }
    }
    
    // MARK: - Column Width Persistence
    
    private func loadPreferences() {
        print("🔧 [TrackListView] Loading preferences...")
        guard !hasLoadedPreferences else { 
            print("🔧 [TrackListView] Preferences already loaded, skipping")
            return 
        }
        hasLoadedPreferences = true
        
        // Visible columns (normalize to columns that exist in the table; always include title + waveform)
        if let stored = UserDefaults.standard.stringArray(forKey: visibleColumnsDefaultsKey) {
            let parsed = Set(stored.compactMap { TrackColumn(rawValue: $0) })
            if !parsed.isEmpty {
                let allowed = Set(TrackColumn.trackListTableColumns)
                visibleColumns = parsed.intersection(allowed).union([.waveformData, .title])
                print("🔧 [TrackListView] Loaded visible columns: \(visibleColumns.map { $0.displayName })")
            } else {
                print("🔧 [TrackListView] No valid visible columns found in stored data: \(stored)")
            }
        } else {
            print("🔧 [TrackListView] No stored visible columns found, using defaults")
        }
        
        // Column widths
        if let dict = UserDefaults.standard.dictionary(forKey: columnWidthsDefaultsKey) as? [String: Double] {
            var result: [TrackColumn: CGFloat] = [:]
            for (key, value) in dict {
                if let col = TrackColumn(rawValue: key) {
                    result[col] = CGFloat(value)
                }
            }
            columnWidths = result
            print("🔧 [TrackListView] Loaded column widths: \(result.map { "\($0.key.displayName): \($0.value)" })")
        } else {
            print("🔧 [TrackListView] No stored column widths found")
        }
        
        print("🔧 [TrackListView] Preferences loading completed")
    }
    
    private func saveVisibleColumns() {
        let arr = visibleColumns.map { $0.rawValue }
        UserDefaults.standard.set(arr, forKey: visibleColumnsDefaultsKey)
    }
    
    private func saveColumnWidths() {
        var dict: [String: Double] = [:]
        for (col, width) in columnWidths {
            dict[col.rawValue] = Double(width)
        }
        UserDefaults.standard.set(dict, forKey: columnWidthsDefaultsKey)
    }


}

// MARK: - Table Width Observer
struct TableWidthObserver: NSViewRepresentable {
    @Binding var columnWidths: [TrackColumn: CGFloat]
    let onWidthChange: () -> Void
    
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        
        // Set up the observer with multiple attempts to find the table view
        DispatchQueue.main.async {
            self.setupObserverWithRetries(context: context, view: view)
        }
        
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        // Also try to set up observer here as a fallback
        if let tableView = findTableView(in: nsView) {
            tableView.columnAutoresizingStyle = .noColumnAutoresizing
            context.coordinator.setupObserver(for: tableView)
        }
    }
    
    private func setupObserverWithRetries(context: Context, view: NSView, attempt: Int = 0) {
        print("🔍 [TrackListView] Attempting to find NSTableView (attempt \(attempt + 1))")
        
        // Try to find the table view in the entire window hierarchy
        if let window = view.window,
           let contentView = window.contentView,
           let tableView = findTableView(in: contentView) {
            print("🔍 [TrackListView] Found NSTableView in window content view")
            tableView.columnAutoresizingStyle = .noColumnAutoresizing
            context.coordinator.setupObserver(for: tableView)
            return
        }
        
        // If not found and we haven't exceeded max attempts, try again
        if attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.setupObserverWithRetries(context: context, view: view, attempt: attempt + 1)
            }
        } else {
            print("❌ [TrackListView] Failed to find NSTableView after 10 attempts")
        }
    }
    
    private func findTableView(in view: NSView) -> NSTableView? {
        if let tableView = view as? NSTableView {
            return tableView
        }
        for subview in view.subviews {
            if let tableView = findTableView(in: subview) {
                return tableView
            }
        }
        return nil
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(columnWidths: $columnWidths, onWidthChange: onWidthChange)
    }
    
    class Coordinator: NSObject {
        @Binding var columnWidths: [TrackColumn: CGFloat]
        let onWidthChange: () -> Void
        private var tableView: NSTableView?
        private var timer: Timer?
        private var hasAppliedInitialWidths = false
        
        init(columnWidths: Binding<[TrackColumn: CGFloat]>, onWidthChange: @escaping () -> Void) {
            self._columnWidths = columnWidths
            self.onWidthChange = onWidthChange
        }
        
        func setupObserver(for tableView: NSTableView) {
            self.tableView = tableView
            
            if !hasAppliedInitialWidths {
                print("🔍 [TrackListView] Applying initial column widths to NSTableView")
                hasAppliedInitialWidths = true
                applyColumnWidths()
            }
            
            // Start a timer to periodically check column widths - reduced frequency for better performance
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.checkColumnWidths()
            }
        }
        
        private func applyColumnWidths() {
            guard let tableView = tableView else { return }
            for column in tableView.tableColumns {
                let trackColumn: TrackColumn? = {
                    switch column.title {
                    case "Title": return .title
                    case "Artist": return .artist
                    case "Album": return .album
                    case "Duration": return .duration
                    case "Rating": return .rating
                    case "Type": return .type
                    case "Date Added": return .dateAdded
                    case "Album Artist": return .albumArtist
                    case "Composer": return .composer
                    case "Waveform": return .waveformData
                    case "Tags": return .generalTags
                    default: return nil
                    }
                }()
                
                if let trackColumn = trackColumn, let savedWidth = columnWidths[trackColumn] {
                    // Only apply if it's significantly different to avoid unnecessary updates
                    if abs(column.width - savedWidth) > 1.0 {
                        column.width = savedWidth
                    }
                }
            }
        }
        
        private func checkColumnWidths() {
            guard let tableView = tableView else { return }
            
            // Ensure auto-resizing remains disabled
            tableView.columnAutoresizingStyle = .noColumnAutoresizing
            
            var updated = false
            
            for column in tableView.tableColumns {
                let title = column.title
                let width = column.width
                
                // Map column title to TrackColumn
                let trackColumn: TrackColumn? = {
                    switch title {
                    case "Title": return .title
                    case "Artist": return .artist
                    case "Album": return .album
                    case "Duration": return .duration
                    case "Rating": return .rating
                    case "Type": return .type
                    case "Date Added": return .dateAdded
                    case "Album Artist": return .albumArtist
                    case "Composer": return .composer
                    case "Waveform": return .waveformData
                    case "Tags": return .generalTags
                    default: return nil
                    }
                }()
                
                if let trackColumn = trackColumn {
                    let currentWidth = columnWidths[trackColumn] ?? 0
                    if abs(currentWidth - width) > 1.0 { // Threshold to avoid noise
                        print("📏 [TrackListView] Column width changed: \(trackColumn.displayName) from \(currentWidth) to \(width)")
                        columnWidths[trackColumn] = width
                        updated = true
                    }
                } else {
                    print("🔍 [TrackListView] Unknown column title: '\(title)' (identifier: \(column.identifier.rawValue))")
                }
            }
            
            if updated {
                onWidthChange()
            }
        }
        
        deinit {
            timer?.invalidate()
        }
    }
}


#Preview {
    let collectionService = CollectionService()
    let trackGroupService = TrackGroupService()
    TrackListView(
        collectionService: collectionService,
        audioService: AudioService(),
        searchService: SearchService(),
        playlistService: PlaylistService(),
        trackGroupService: trackGroupService,
        rowsModel: TrackListRowsModel()
    )
    .environmentObject(WaveformServiceHolder())
}


/// Finds the track list's `NSTableView` (for saving and restoring the scroll position per view):
/// the table registers itself; otherwise it is looked up from the selection handler's window.
final class TrackTableLocator {
    weak var anchor: NSView?
    weak var explicitTable: NSTableView?
    var tableView: NSTableView? { explicitTable ?? findTrackListNSTableView(in: anchor?.window?.contentView) }
}

/// Menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { handler() }
}

// MARK: - Table Selection Handler
struct TableSelectionHandler: NSViewRepresentable {
    @Binding var selectedDisplayItems: Set<TrackDisplayItem.ID>
    let displayItems: [TrackDisplayItem]
    var locator: TrackTableLocator? = nil
    let onKeyPressA: () -> Void
    let onKeyPressBackspace: () -> Void
    let onGoToCurrentTrack: () -> Void
    
    func makeNSView(context: Context) -> NSView {
        let view = TableSelectionView(selectedDisplayItems: _selectedDisplayItems)
        locator?.anchor = view
        view.displayItems = displayItems
        view.onKeyPressA = onKeyPressA
        view.onKeyPressBackspace = onKeyPressBackspace
        view.onGoToCurrentTrack = onGoToCurrentTrack
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        if let view = nsView as? TableSelectionView {
            view.displayItems = displayItems
            view.onKeyPressA = onKeyPressA
            view.onKeyPressBackspace = onKeyPressBackspace
            view.onGoToCurrentTrack = onGoToCurrentTrack
            view.hasSelection = !selectedDisplayItems.isEmpty
            DispatchQueue.main.async {
                view.applyAllowsTypeSelect()
            }
        }
    }
}

class TableSelectionView: NSView {
    var selectedDisplayItems: Binding<Set<TrackDisplayItem.ID>>
    var displayItems: [TrackDisplayItem] = []
    var onKeyPressA: (() -> Void)?
    var onKeyPressBackspace: (() -> Void)?
    var onGoToCurrentTrack: (() -> Void)?
    var hasSelection = false
    
    init(selectedDisplayItems: Binding<Set<TrackDisplayItem.ID>>) {
        self.selectedDisplayItems = selectedDisplayItems
        super.init(frame: .zero)
        self.wantsLayer = true
    }
    
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        
        if window != nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                return self?.handleMouseDown(event) ?? event
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                return self?.handleKeyDown(event) ?? event
            }
            DispatchQueue.main.async { [weak self] in
                self?.applyAllowsTypeSelect()
            }
        }
    }
    
    deinit {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }
    
    /// `NSTableView` receives key events before SwiftUI background views; disable type-select and handle shortcuts in a local monitor.
    func applyAllowsTypeSelect() {
        guard let tableView = findTableView(in: window?.contentView) else { return }
        tableView.allowsTypeSelect = false
    }
    
    /// True when keyboard focus is on the track table or an embedded row view (used for ⌘A / delete / ⌘L).
    private func firstResponderIsInTrackTable(_ tableView: NSTableView, firstResponder: NSResponder?) -> Bool {
        if firstResponder === tableView || firstResponder === tableView.enclosingScrollView {
            return true
        }
        var r: NSResponder? = firstResponder
        while let view = r as? NSView {
            if view === tableView { return true }
            r = view.superview
        }
        return false
    }
    
    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        let key = event.charactersIgnoringModifiers ?? ""

        guard let window = self.window, window === event.window else { return event }
        guard let tableView = findTableView(in: window.contentView) else { return event }

        let fr = window.firstResponder
        if fr is NSTextField { return event }
        if let tv = fr as? NSTextView, tv.isEditable { return event }

        guard firstResponderIsInTrackTable(tableView, firstResponder: fr) else { return event }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if modifiers.contains(.command), key == "a" {
            onKeyPressA?()
            return nil
        }
        if event.keyCode == 51, hasSelection {
            onKeyPressBackspace?()
            return nil
        }
        if modifiers.contains(.command), key == "l" {
            onGoToCurrentTrack?()
            return nil
        }
        return event
    }
    
    private func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window = self.window, window == event.window else { return event }
        
        // Double-click (play) and click-to-edit are the table's own (`TrackNSTable`).
        // Check if we are in an editing state (text field/view is first responder)
        // This handles the case where user is editing a tag and clicks another row
        let firstResponder = window.firstResponder
        let isEditing = firstResponder is NSTextView || firstResponder is NSTextField
        
        if isEditing {
            if let tableView = findTableView(in: window.contentView) {
                // Convert point to table view coordinates
                let locationInTable = tableView.convert(event.locationInWindow, from: nil)
                
                // Check if the click is within the table view
                if tableView.bounds.contains(locationInTable) {
                    // Get the row at the clicked location
                    let row = tableView.row(at: locationInTable)
                    
                    if row >= 0 && row < displayItems.count {
                        // If we clicked a row while editing, we want to:
                        // 1. Make table first responder (ends editing)
                        // 2. Select the row immediately
                        
                        window.makeFirstResponder(tableView)
                        
                        // Only handle simple clicks (no modifiers) manually to ensure immediate selection
                        // Let the table handle complex selections (shift/cmd click) naturally
                        let modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                        if modifierFlags.isEmpty {
                            let displayItem = displayItems[row]
                            
                            // Update SwiftUI binding
                            DispatchQueue.main.async {
                                self.selectedDisplayItems.wrappedValue = [displayItem.id]
                            }
                            
                            // Update visual selection
                            let indexSet = IndexSet(integer: row)
                            tableView.selectRowIndexes(indexSet, byExtendingSelection: false)
                            
                            // Consume the event since we handled it
                            return nil
                        }
                    }
                }
            }
        }
        
        return event
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func hitTest(_ point: NSPoint) -> NSView? {
        return super.hitTest(point)
    }
    
    // Right clicks: the table shows the menu and selects the clicked row (`TrackListTableView`).

    private func findTableView(in view: NSView?) -> NSTableView? {
        findTrackListNSTableView(in: view)
    }
}

// MARK: - Editable Track Cell

/// Shared single-click-to-edit timer for `EditableTrackCell` (folder table; the main track
/// list edits with its own AppKit text fields).
///
/// Cells never take clicks themselves (so a press on any text cell can start a native row drag);
/// the folder table's AppKit mouse monitor reports presses on already selected editable cells here.
/// One instance serves every cell, so rows carry no per-cell click counters or work items.
/// Only one cell can have a pending click at a time.
@MainActor
final class InlineEditClickTracker {
    struct Key: Hashable {
        let trackId: Int
        let property: String
    }

    static let shared = InlineEditClickTracker()

    /// Selected `EditableTrackCell`s listen for their key here.
    let editRequests = PassthroughSubject<Key, Never>()

    /// Delay before a single click on a selected cell starts editing (a second click cancels it).
    private let editDelay: TimeInterval = 0.5
    /// A press that moves further than this (points) is not a click.
    private let clickSlop: CGFloat = 4

    private var pendingKey: Key?
    private var pendingWork: DispatchWorkItem?
    /// Bumped by every new press, so an older press still waiting for its mouse-up gives up.
    private var pressGeneration = 0

    private init() {}

    /// Editable column (by `NSTableColumn.title`) to the metadata property it edits.
    static func property(forColumnTitle title: String) -> String? {
        switch title {
        case "Title": return "title"
        case "Artist": return "artist"
        case "Album": return "album"
        case "Composer": return "composer"
        default: return nil
        }
    }

    /// Row and edited property for a plain single press on an editable cell of `tableView`, or nil.
    /// Used by the tables' AppKit mouse monitors; the caller checks that the row was selected.
    static func editableCellPress(_ event: NSEvent, in tableView: NSTableView, window: NSWindow) -> (row: Int, property: String)? {
        guard event.clickCount == 1,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
              window.contentView?.hitTest(event.locationInWindow)?.isDescendant(of: tableView) == true else { return nil }
        let point = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: point)
        let column = tableView.column(at: point)
        guard row >= 0, column >= 0, column < tableView.tableColumns.count,
              let property = property(forColumnTitle: tableView.tableColumns[column].title) else { return nil }
        return (row, property)
    }

    /// A plain mouse-down on an editable cell of a row that was already selected.
    ///
    /// The table still gets the event (selection, row drag). Once the button is released, the
    /// press counts as a click only if no drag started and the pointer stayed put; the edit then
    /// starts after `editDelay` unless a second click arrives.
    func pressOnSelectedCell(_ key: Key) {
        cancelPending()
        pressGeneration += 1
        let generation = pressGeneration
        let dragPasteboardChange = NSPasteboard(name: .drag).changeCount
        let start = NSEvent.mouseLocation
        let deadline = Date().addingTimeInterval(10)

        func check() {
            guard generation == pressGeneration else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 {
                // Still pressed: the table is tracking the press, or a drag is under way.
                guard Date() < deadline else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { check() }
                return
            }
            let end = NSEvent.mouseLocation
            let moved = hypot(end.x - start.x, end.y - start.y)
            guard NSPasteboard(name: .drag).changeCount == dragPasteboardChange, moved <= clickSlop else { return }
            registerClick(key)
        }
        DispatchQueue.main.async { check() }
    }

    private func registerClick(_ key: Key) {
        // A multi-click is never an edit (the AppKit row monitors consume its second mouse-down).
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
            cancelPending()
            return
        }
        cancelPending()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingKey == key else { return }
            self.pendingKey = nil
            self.pendingWork = nil
            self.editRequests.send(key)
        }
        pendingKey = key
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + editDelay, execute: work)
    }

    func cancel(_ key: Key) {
        if pendingKey == key { cancelPending() }
    }

    func cancel(trackId: Int) {
        pressGeneration += 1
        if pendingKey?.trackId == trackId { cancelPending() }
    }

    private func cancelPending() {
        pendingWork?.cancel()
        pendingWork = nil
        pendingKey = nil
    }
}

/// Inline-editable text cell.
///
/// Rows show a plain `Text`; the `TextField` (with its draft and focus state) exists only while
/// the cell is being edited. Editing starts with a single click on an already selected row
/// (recognized by the table's AppKit mouse monitor, see `InlineEditClickTracker`) and commits on
/// Return, on losing focus or when the row is deselected. The label never takes clicks, so
/// selection, double-click and whole-row dragging stay with the table.
/// `metadataManager` is deliberately not observed: the cell's value comes from its row.
struct EditableTrackCell: View {
    let text: String
    let trackId: Int?
    let property: String
    let isSelected: Bool
    var fontWeight: Font.Weight? = nil
    let metadataManager: TrackMetadataManager

    @State private var isEditing = false
    /// The last value committed here, shown until the row's own text changes (saving is async).
    @State private var committed: CommittedEdit?

    private struct CommittedEdit: Equatable {
        let trackId: Int?
        let value: String
        let replacedText: String
    }

    init(
        text: String,
        trackId: Int?,
        property: String,
        isSelected: Bool,
        fontWeight: Font.Weight? = nil,
        metadataManager: TrackMetadataManager
    ) {
        self.text = text
        self.trackId = trackId
        self.property = property
        self.isSelected = isSelected
        self.fontWeight = fontWeight
        self.metadataManager = metadataManager
    }

    private var displayedText: String {
        if let committed, committed.trackId == trackId, committed.replacedText == text { return committed.value }
        return text
    }

    private var clickKey: InlineEditClickTracker.Key {
        InlineEditClickTracker.Key(trackId: trackId ?? -1, property: property)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if isEditing {
                InlineTextFieldEditor(initialText: displayedText, isSelected: isSelected, onCommit: commitEdit)
            } else if isSelected, trackId != nil {
                // Only selected cells listen for an edit request (a handful of rows at most).
                label
                    .onReceive(InlineEditClickTracker.shared.editRequests) { key in
                        if key == clickKey, isSelected {
                            isEditing = true
                        }
                    }
            } else {
                label
            }
        }
        .onChange(of: isSelected) { _, selected in
            if !selected {
                InlineEditClickTracker.shared.cancel(clickKey)
            }
        }
        .onChange(of: trackId) { _, _ in
            // Rows are positional: this cell now shows another track.
            isEditing = false
            committed = nil
        }
    }

    private var label: some View {
        Text(displayedText)
            .fontWeight(fontWeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Clicks and drags go to the table (row selection, double-click, row drag).
            .allowsHitTesting(false)
    }

    private func commitEdit(_ value: String) {
        guard isEditing else { return }
        isEditing = false
        guard value != text, let trackId else { return }
        committed = CommittedEdit(trackId: trackId, value: value, replacedText: text)
        Task { @MainActor in
            try? await metadataManager.updateTrackMetadata(trackId: trackId, updates: [property: value])
        }
    }
}

/// The `TextField` used while an `EditableTrackCell` is being edited. Created on demand.
private struct InlineTextFieldEditor: View {
    let isSelected: Bool
    let onCommit: (String) -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(initialText: String, isSelected: Bool, onCommit: @escaping (String) -> Void) {
        self.isSelected = isSelected
        self.onCommit = onCommit
        _draft = State(initialValue: initialText)
    }

    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onSubmit { onCommit(draft) }
            .onChange(of: isFocused) { _, focused in
                if !focused { onCommit(draft) }
            }
            .onChange(of: isSelected) { _, selected in
                if !selected { onCommit(draft) }
            }
            .onAppear { isFocused = true }
    }
}

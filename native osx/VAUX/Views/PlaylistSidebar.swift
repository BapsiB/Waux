import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CoreTransferable

struct PlaylistSidebar: View {
    @ObservedObject var playlistService: PlaylistService
    @Binding var selectedItem: SelectableItem?
    @State private var showingCreatePlaylistSheet = false
    @State private var showingCreateFolderSheet = false
    @State private var showingRenameSheet = false
    @State private var showingRenameFolderSheet = false
    @State private var showingDuplicateSheet = false
    @State private var showingExportSheet = false
    @State private var newPlaylistName = ""
    @State private var newFolderName = ""
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""
    @State private var playlistToRename: Playlist?
    @State private var folderToRename: PlaylistFolder?
    @State private var playlistToDuplicate: Playlist?
    @State private var playlistToExport: Playlist?
    @State private var renamePlaylistName = ""
    @State private var renameFolderName = ""
    @State private var duplicatePlaylistName = ""
    @State private var parentFolderForNewFolder: PlaylistFolder?
    @State private var parentFolderForNewPlaylist: PlaylistFolder?
    
    // Computed property to generate hierarchical items
    private var hierarchicalItems: [HierarchicalItem] {
        var items: [HierarchicalItem] = []
        
        // Add root-level folders first
        let rootFolders = playlistService.folders.filter { $0.parentFolderId == nil }
        for folder in rootFolders.sorted(by: { $0.name < $1.name }) {
            items.append(HierarchicalItem(type: .folder(folder), depth: 0))
            addChildItems(for: folder, to: &items, depth: 1)
        }
        
        // Add root-level playlists
        let rootPlaylists = playlistService.playlists.filter { $0.folderId == nil }
        for playlist in rootPlaylists.sorted(by: { $0.name < $1.name }) {
            items.append(HierarchicalItem(type: .playlist(playlist), depth: 0))
        }
        
        return items
    }
    
    private func addChildItems(for folder: PlaylistFolder, to items: inout [HierarchicalItem], depth: Int) {
        let isExpanded = playlistService.folderExpandedStates[folder.id] ?? folder.isExpanded
        
        if isExpanded {
            // Add child folders
            let childFolders = playlistService.folders.filter { $0.parentFolderId == folder.id }
            for childFolder in childFolders.sorted(by: { $0.name < $1.name }) {
                items.append(HierarchicalItem(type: .folder(childFolder), depth: depth))
                addChildItems(for: childFolder, to: &items, depth: depth + 1)
            }
            
            // Add playlists in this folder
            let folderPlaylists = playlistService.playlists.filter { $0.folderId == folder.id }
            for playlist in folderPlaylists.sorted(by: { $0.name < $1.name }) {
                items.append(HierarchicalItem(type: .playlist(playlist), depth: depth))
            }
        }
    }
    
    var body: some View {
        VStack {
            HStack {
                Text("Playlists")
                    .font(.headline)
                
                Spacer()
                
                Menu {
                    Button("Create Playlist") {
                        newPlaylistName = ""
                        showingCreatePlaylistSheet = true
                    }
                    
                    Button("Create Folder") {
                        newFolderName = ""
                        parentFolderForNewFolder = nil
                        showingCreateFolderSheet = true
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(AppStyle.mainColor)
                }
                .buttonStyle(PlainButtonStyle())
                .focusable(false)
                .help("Create new playlist or folder")
            }
            .padding()
            
            if playlistService.isLoading {
                ProgressView("Loading playlists...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if playlistService.playlists.isEmpty {
                VStack {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 32))
                        .foregroundColor(.gray)
                    Text("No playlists")
                        .font(.caption)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(hierarchicalItems, id: \.id) { item in
                        HierarchicalItemView(
                            item: item,
                            selectedItem: $selectedItem,
                            playlistService: playlistService,
                            onPlaylistRename: { playlist in
                                playlistToRename = playlist
                                renamePlaylistName = playlist.name
                                showingRenameSheet = true
                            },
                            onPlaylistDuplicate: { playlist in
                                playlistToDuplicate = playlist
                                duplicatePlaylistName = "\(playlist.name) Copy"
                                showingDuplicateSheet = true
                            },
                            onPlaylistExport: { playlist in
                                playlistToExport = playlist
                                showingExportSheet = true
                            },
                            onPlaylistDelete: { playlist in
                                deletePlaylist(playlist)
                            },
                            onFolderRename: { folder in
                                folderToRename = folder
                                renameFolderName = folder.name
                                showingRenameFolderSheet = true
                            },
                            onFolderDelete: { folder in
                                deleteFolder(folder)
                            },
                            onCreateSubfolder: { parentFolder in
                                newFolderName = ""
                                parentFolderForNewFolder = parentFolder
                                showingCreateFolderSheet = true
                            },
                            onCreatePlaylistInFolder: { parentFolder in
                                newPlaylistName = ""
                                parentFolderForNewPlaylist = parentFolder
                                showingCreatePlaylistSheet = true
                            },
                            onDrop: { providers, playlist in
                                handleDrop(providers: providers, into: playlist)
                            }
                        )
                    }
                }
                .listStyle(PlainListStyle())
                .onDrop(of: [UTType.plainText], delegate: OrganizationalDropDelegate(isTargeted: .constant(false)) { providers in
                    handleRootLevelDrop(providers: providers)
                })
            }
        }
        .frame(width: 200)
        .background(Color(.textBackgroundColor))
        .sheet(isPresented: $showingCreatePlaylistSheet) {
            CreatePlaylistSheet(
                newPlaylistName: $newPlaylistName,
                parentFolder: parentFolderForNewPlaylist,
                onCancel: {
                    showingCreatePlaylistSheet = false
                    parentFolderForNewPlaylist = nil
                },
                onCreate: {
                    createPlaylist()
                    showingCreatePlaylistSheet = false
                }
            )
        }
        .sheet(isPresented: $showingCreateFolderSheet) {
            CreateFolderSheet(
                newFolderName: $newFolderName,
                parentFolder: parentFolderForNewFolder,
                onCancel: {
                    showingCreateFolderSheet = false
                    parentFolderForNewFolder = nil
                },
                onCreate: {
                    createFolder()
                    showingCreateFolderSheet = false
                    parentFolderForNewFolder = nil
                }
            )
        }
        .sheet(isPresented: $showingRenameSheet) {
            RenamePlaylistSheet(
                playlistName: $renamePlaylistName,
                onCancel: {
                    showingRenameSheet = false
                    playlistToRename = nil
                },
                onRename: {
                    renamePlaylist()
                    showingRenameSheet = false
                    playlistToRename = nil
                }
            )
        }
        .sheet(isPresented: $showingRenameFolderSheet) {
            RenameFolderSheet(
                folderName: $renameFolderName,
                onCancel: {
                    showingRenameFolderSheet = false
                    folderToRename = nil
                },
                onRename: {
                    renameFolder()
                    showingRenameFolderSheet = false
                    folderToRename = nil
                }
            )
        }
        .sheet(isPresented: $showingDuplicateSheet) {
            DuplicatePlaylistSheet(
                playlistName: $duplicatePlaylistName,
                onCancel: {
                    showingDuplicateSheet = false
                    playlistToDuplicate = nil
                },
                onDuplicate: {
                    duplicatePlaylist()
                    showingDuplicateSheet = false
                    playlistToDuplicate = nil
                }
            )
        }
        .sheet(isPresented: $showingExportSheet) {
            ExportPlaylistSheet(
                playlist: playlistToExport,
                playlistService: playlistService,
                onCancel: {
                    showingExportSheet = false
                    playlistToExport = nil
                },
                onExportFiles: { destinationURL in
                    exportPlaylistFiles(to: destinationURL)
                    showingExportSheet = false
                    playlistToExport = nil
                },
                onExportCSV: { destinationURL in
                    exportPlaylistCSV(to: destinationURL)
                    showingExportSheet = false
                    playlistToExport = nil
                }
            )
        }
        .alert("Error", isPresented: $showingErrorAlert) {
            Button("OK") { }
        } message: {
            Text(errorMessage)
        }
        .onAppear {
            Task {
                do {
                    try await playlistService.loadFolders()
                } catch {
                    await MainActor.run {
                        errorMessage = error.localizedDescription
                        showingErrorAlert = true
                    }
                }
            }
        }
    }
    
    private func createPlaylist() {
        let trimmedName = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            errorMessage = "Playlist name cannot be empty"
            showingErrorAlert = true
            return
        }
        
        Task {
            do {
                _ = try await playlistService.createPlaylist(name: trimmedName, folderId: parentFolderForNewPlaylist?.id)
                // Playlist is created but not automatically selected
                // Clear the parent folder reference
                await MainActor.run {
                    parentFolderForNewPlaylist = nil
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func createFolder() {
        let trimmedName = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            errorMessage = "Folder name cannot be empty"
            showingErrorAlert = true
            return
        }
        
        Task {
            do {
                _ = try await playlistService.createFolder(name: trimmedName, parentFolderId: parentFolderForNewFolder?.id)
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func renamePlaylist() {
        guard let playlist = playlistToRename else { return }
        
        let trimmedName = renamePlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            errorMessage = "Playlist name cannot be empty"
            showingErrorAlert = true
            return
        }
        
        Task {
            do {
                try await playlistService.renamePlaylist(playlistId: playlist.id, newName: trimmedName)
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func renameFolder() {
        guard let folder = folderToRename else { return }
        
        let trimmedName = renameFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            errorMessage = "Folder name cannot be empty"
            showingErrorAlert = true
            return
        }
        
        Task {
            do {
                try await playlistService.renameFolder(folderId: folder.id, newName: trimmedName)
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func duplicatePlaylist() {
        guard let playlist = playlistToDuplicate else { return }
        
        let trimmedName = duplicatePlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            errorMessage = "Playlist name cannot be empty"
            showingErrorAlert = true
            return
        }
        
        Task {
            do {
                let newPlaylist = try await playlistService.duplicatePlaylist(playlistId: playlist.id, newName: trimmedName)
                // Optionally select the new playlist
                await MainActor.run {
                    selectedItem = .playlist(newPlaylist)
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func deletePlaylist(_ playlist: Playlist) {
        Task {
            do {
                try await playlistService.deletePlaylist(playlistId: playlist.id)
                // If the deleted playlist was selected, clear the selection
                await MainActor.run {
                    if case .playlist(let selectedPlaylist) = selectedItem, selectedPlaylist.id == playlist.id {
                        selectedItem = nil
                    }
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func deleteFolder(_ folder: PlaylistFolder) {
        Task {
            do {
                try await playlistService.deleteFolder(folderId: folder.id)
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func exportPlaylistFiles(to destinationURL: URL) {
        guard let playlist = playlistToExport else { return }
        
        Task {
            do {
                try await playlistService.exportPlaylistFiles(playlistId: playlist.id, destinationURL: destinationURL)
                await MainActor.run {
                    // Show success message or notification
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func exportPlaylistCSV(to destinationURL: URL) {
        guard let playlist = playlistToExport else { return }
        
        Task {
            do {
                try await playlistService.exportPlaylistCSV(playlistId: playlist.id, destinationURL: destinationURL)
                await MainActor.run {
                    // Show success message or notification
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }

    /// Track drops: a table row drag brings one provider per dragged row (each with
    /// newline-separated paths). All providers are read first, then added in one call, so the
    /// tracks keep their row order and one snackbar reports the result.
    private func handleDrop(providers: [NSItemProvider], into playlist: Playlist) -> Bool {
        let textProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }
        print("🔍 [PlaylistSidebar] handleDrop: playlist \(playlist.name), providers \(providers.count), text \(textProviders.count)")
        Task { @MainActor in
            DragStateManager.shared.reset()
        }
        guard !textProviders.isEmpty else { return false }

        let texts = DroppedTexts(count: textProviders.count)
        let group = DispatchGroup()
        for (index, provider) in textProviders.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: NSString.self) { object, error in
                if let error {
                    print("   - ❌ Error loading dropped text: \(error)")
                }
                texts.set(index, (object as? NSString) as String?)
                group.leave()
            }
        }
        group.notify(queue: .main) {
            var seen = Set<String>()
            let paths = texts.inOrder()
                .flatMap { $0.split(separator: "\n") }
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            print("   - Parsed \(paths.count) paths")
            guard !paths.isEmpty else {
                print("   - ⚠️ No valid paths found")
                return
            }
            addDroppedTracks(paths: paths, to: playlist)
        }
        return true
    }

    private func addDroppedTracks(paths: [String], to playlist: Playlist) {
        Task {
            print("   - 🚀 Adding tracks to playlist...")
            do {
                let result = try await playlistService.addTracksToPlaylist(playlistId: playlist.id, trackPaths: paths)
                print("   - ✅ Finished adding tracks: \(result.newTracks) new, \(result.duplicateTracks) duplicates")
                
                if result.duplicateTracks > 0 {
                    let name = playlist.name
                    let dup = result.duplicateTracks
                    let new = result.newTracks
                    let message: String
                    if new > 0 {
                        let added = new == 1 ? "1 track" : "\(new) tracks"
                        if dup == 1 {
                            message = "Added \(added). One was already in \"\(name)\"."
                        } else {
                            message = "Added \(added). \(dup) were already in \"\(name)\"."
                        }
                    } else if dup == 1 {
                        message = "That track was already in \"\(name)\""
                    } else {
                        message = "\(dup) tracks were already in \"\(name)\""
                    }
                    await MainActor.run {
                        playlistService.showSnackbar(message: message)
                    }
                }
            } catch {
                print("     - ❌ Failed to add tracks: \(error)")
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showingErrorAlert = true
                }
            }
        }
    }
    
    private func handleRootLevelDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                _ = provider.loadObject(ofClass: NSString.self) { object, error in
                    guard let dragData = object as? String else { return }
                    
                    Task { @MainActor in
                        do {
                            if dragData.hasPrefix("playlist:") {
                                let playlistId = String(dragData.dropFirst("playlist:".count))
                                // Validate that playlist exists and is not already at root level
                                if let playlist = playlistService.playlists.first(where: { $0.id == playlistId }),
                                   playlist.folderId != nil {
                                    try await playlistService.movePlaylistToFolder(playlistId: playlistId, folderId: nil)
                                }
                            } else if dragData.hasPrefix("folder:") {
                                let folderId = String(dragData.dropFirst("folder:".count))
                                // Validate that folder exists and is not already at root level
                                if let folder = playlistService.folders.first(where: { $0.id == folderId }),
                                   folder.parentFolderId != nil {
                                    try await playlistService.moveFolderToFolder(folderId: folderId, parentFolderId: nil)
                                }
                            }
                        } catch {
                            errorMessage = error.localizedDescription
                            showingErrorAlert = true
                        }
                    }
                }
                Task { @MainActor in
                    DragStateManager.shared.reset()
                }
                return true
            }
        }
        return false
    }
    

}

/// Drop handling for targets that only take playlist / folder moves (sidebar folder rows and the
/// empty sidebar area). Track drags are refused up front, so they get the standard "not
/// accepted" feedback (no highlight, the drag image returns) instead of a drop that does nothing.
private struct OrganizationalDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let perform: ([NSItemProvider]) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        DragStateManager.shared.isOrganizationalDrag && info.hasItemsConforming(to: [UTType.plainText])
    }

    func dropEntered(info: DropInfo) {
        isTargeted = true
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        return perform(info.itemProviders(for: [UTType.plainText]))
    }
}

/// AppKit drop target for track drags, placed behind a sidebar row.
///
/// SwiftUI's `.onDrop` / `.dropDestination` accept a drop with `animatesToDestination` set but
/// never give the dragged items a destination frame, so after a drop the dragged rows' image slid
/// off to the side. This view accepts the same plain-text payload (one pasteboard item per dragged
/// row) and lets the image simply disappear. It ignores clicks (`hitTest` returns nil), so the
/// row's selection, context menu and its own drag stay with SwiftUI.
private struct TrackDropTarget: NSViewRepresentable {
    @Binding var isTargeted: Bool
    let accepts: () -> Bool
    let onDrop: ([NSItemProvider]) -> Bool

    func makeNSView(context: Context) -> TrackDropTargetView {
        TrackDropTargetView()
    }

    func updateNSView(_ view: TrackDropTargetView, context: Context) {
        let isTargeted = $isTargeted
        view.onTargeted = { targeted in
            if isTargeted.wrappedValue != targeted {
                isTargeted.wrappedValue = targeted
            }
        }
        view.accepts = accepts
        view.onDrop = onDrop
    }
}

private final class TrackDropTargetView: NSView {
    var onTargeted: (Bool) -> Void = { _ in }
    var accepts: () -> Bool = { true }
    var onDrop: ([NSItemProvider]) -> Bool = { _ in false }
    private var isAccepting = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.string])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isAccepting = accepts()
        onTargeted(isAccepting)
        return isAccepting ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        isAccepting ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onTargeted(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onTargeted(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onTargeted(false)
        guard isAccepting else { return false }
        let providers = (sender.draggingPasteboard.pasteboardItems ?? [])
            .compactMap { $0.string(forType: .string) }
            .map { NSItemProvider(object: $0 as NSString) }
        guard !providers.isEmpty else { return false }
        // No destination frames: the drag image disappears instead of animating somewhere.
        sender.animatesToDestination = false
        return onDrop(providers)
    }
}

/// Text read from several drop providers, kept in provider order.
private final class DroppedTexts: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String?]

    init(count: Int) {
        texts = Array(repeating: nil, count: count)
    }

    func set(_ index: Int, _ text: String?) {
        lock.lock()
        texts[index] = text
        lock.unlock()
    }

    func inOrder() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return texts.compactMap { $0 }
    }
}

struct CreatePlaylistSheet: View {
    @Binding var newPlaylistName: String
    let parentFolder: PlaylistFolder?
    @FocusState private var isTextFieldFocused: Bool
    let onCancel: () -> Void
    let onCreate: () -> Void
    
    var body: some View {
        VStack(spacing: 20) {
            Text("Create New Playlist")
                .font(.title2)
                .fontWeight(.semibold)
            
            if let folder = parentFolder {
                Text("Creating playlist in folder: \(folder.name)")
                    .font(.body)
                    .foregroundColor(.blue)
            } else {
                Text("Enter a name for your new playlist")
                    .font(.body)
                    .foregroundColor(.secondary)
            }
            
            TextField("Playlist name", text: $newPlaylistName)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .focused($isTextFieldFocused)
                .onSubmit {
                    if !newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onCreate()
                    }
                }
            
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.bordered)
                
                Button("Create") {
                    onCreate()
                }
                .buttonStyle(.borderedProminent)
                .disabled(newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 300)
        .onAppear {
            // Automatically focus the text field when the sheet appears
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isTextFieldFocused = true
            }
        }
    }
}

struct RenamePlaylistSheet: View {
    @Binding var playlistName: String
    @FocusState private var isTextFieldFocused: Bool
    let onCancel: () -> Void
    let onRename: () -> Void
    
    var body: some View {
        VStack(spacing: 20) {
            Text("Rename Playlist")
                .font(.title2)
                .fontWeight(.semibold)
            
            Text("Enter a new name for the playlist")
                .font(.body)
                .foregroundColor(.secondary)
            
            TextField("Playlist name", text: $playlistName)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .focused($isTextFieldFocused)
                .onSubmit {
                    if !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onRename()
                    }
                }
            
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.bordered)
                
                Button("Rename") {
                    onRename()
                }
                .buttonStyle(.borderedProminent)
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 300)
        .onAppear {
            // Automatically focus the text field when the sheet appears
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isTextFieldFocused = true
            }
        }
    }
}

struct DuplicatePlaylistSheet: View {
    @Binding var playlistName: String
    @FocusState private var isTextFieldFocused: Bool
    let onCancel: () -> Void
    let onDuplicate: () -> Void
    
    var body: some View {
        VStack(spacing: 20) {
            Text("Duplicate Playlist")
                .font(.title2)
                .fontWeight(.semibold)
            
            Text("Enter a name for the duplicated playlist")
                .font(.body)
                .foregroundColor(.secondary)
            
            TextField("Playlist name", text: $playlistName)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .focused($isTextFieldFocused)
                .onSubmit {
                    if !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onDuplicate()
                    }
                }
            
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.bordered)
                
                Button("Duplicate") {
                    onDuplicate()
                }
                .buttonStyle(.borderedProminent)
                .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 300)
        .onAppear {
            // Automatically focus the text field when the sheet appears
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isTextFieldFocused = true
            }
        }
    }
}

struct ExportPlaylistSheet: View {
    let playlist: Playlist?
    let playlistService: PlaylistService
    let onCancel: () -> Void
    let onExportFiles: (URL) -> Void
    let onExportCSV: (URL) -> Void
    
    @State private var selectedExportType: ExportType = .files
    @State private var showingFilePicker = false
    @State private var showingCSVPicker = false
    
    enum ExportType: String, CaseIterable {
        case files = "files"
        case csv = "csv"
        
        var displayName: String {
            switch self {
            case .files:
                return "Export Files"
            case .csv:
                return "Export CSV"
            }
        }
        
        var description: String {
            switch self {
            case .files:
                return "Copy all audio files to a selected folder"
            case .csv:
                return "Export track metadata to a CSV file"
            }
        }
    }
    
    var body: some View {
        VStack(spacing: 20) {
            Text("Export Playlist")
                .font(.title2)
                .fontWeight(.semibold)
            
            if let playlist = playlist {
                Text("Exporting: \(playlist.name)")
                    .font(.body)
                    .foregroundColor(.secondary)
                
                Text("\(playlist.trackIds.count) tracks")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            VStack(alignment: .leading, spacing: 12) {
                ForEach(ExportType.allCases, id: \.self) { exportType in
                    Button(action: {
                        selectedExportType = exportType
                        if exportType == .files {
                            showingFilePicker = true
                        } else {
                            showingCSVPicker = true
                        }
                    }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(exportType.displayName)
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                
                                Text(exportType.description)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            
                            Spacer()
                            
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding()
                        .background(Color(.textBackgroundColor))
                        .cornerRadius(8)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(width: 400)
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    onExportFiles(url)
                }
            case .failure(let error):
                print("File picker error: \(error)")
            }
        }
        .fileExporter(
            isPresented: $showingCSVPicker,
            document: CSVExportDocument(playlist: playlist, playlistService: playlistService),
            contentType: .commaSeparatedText,
            defaultFilename: playlist?.name ?? "playlist"
        ) { result in
            switch result {
            case .success(let url):
                onExportCSV(url)
            case .failure(let error):
                print("CSV export error: \(error)")
            }
        }
    }
}

// MARK: - Hierarchical Display Support

struct HierarchicalItem: Identifiable {
    enum ItemType {
        case folder(PlaylistFolder)
        case playlist(Playlist)
    }
    
    let type: ItemType
    let depth: Int
    
    var id: String {
        switch type {
        case .folder(let folder):
            return "folder_\(folder.id)"
        case .playlist(let playlist):
            return "playlist_\(playlist.id)"
        }
    }
}

struct HierarchicalItemView: View {
    let item: HierarchicalItem
    @Binding var selectedItem: SelectableItem?
    @ObservedObject var playlistService: PlaylistService
    let onPlaylistRename: (Playlist) -> Void
    let onPlaylistDuplicate: (Playlist) -> Void
    let onPlaylistExport: (Playlist) -> Void
    let onPlaylistDelete: (Playlist) -> Void
    let onFolderRename: (PlaylistFolder) -> Void
    let onFolderDelete: (PlaylistFolder) -> Void
    let onCreateSubfolder: (PlaylistFolder) -> Void
    let onCreatePlaylistInFolder: (PlaylistFolder) -> Void
    let onDrop: ([NSItemProvider], Playlist) -> Bool
    
    @State private var draggedOver = false
    
    private var indentationWidth: CGFloat {
        CGFloat(item.depth * 16)
    }
    
    var body: some View {
        HStack(spacing: 0) {
            // Indentation spacer
            if item.depth > 0 {
                Spacer()
                    .frame(width: indentationWidth)
            }
            
            switch item.type {
            case .folder(let folder):
                FolderItemView(
                    folder: folder,
                    playlistService: playlistService,
                    isSelected: {
                        if case .folder(let selectedFolder) = selectedItem {
                            return selectedFolder.id == folder.id
                        }
                        return false
                    }(),
                    onSelect: { selectedItem = .folder(folder) },
                    onRename: { onFolderRename(folder) },
                    onDelete: { onFolderDelete(folder) },
                    onCreateSubfolder: { onCreateSubfolder(folder) },
                    onCreatePlaylist: { onCreatePlaylistInFolder(folder) },
                    draggedOver: draggedOver
                )
                .offset(x: -5) // Move folders 5px to the left
                .onDrag {
                    print("🧲 [SidebarDrag] onDrag begin (kind=folder, id=\(folder.id))")
                    Task { @MainActor in
                        DragStateManager.shared.beginFolderDrag()
                    }
                    return NSItemProvider(object: "folder:\(folder.id)" as NSString)
                }
                .onDrop(of: [UTType.plainText], delegate: OrganizationalDropDelegate(isTargeted: $draggedOver) { providers in
                    handleFolderDrop(providers: providers, targetFolder: folder)
                })
                .onHover { hovering in
                    if hovering {
                        print("📦 [FolderItemView] hover enter for folder=\(folder.name) | orgDrag=\(DragStateManager.shared.isOrganizationalDrag)")
                    } else {
                        print("📦 [FolderItemView] hover leave for folder=\(folder.name) | orgDrag=\(DragStateManager.shared.isOrganizationalDrag)")
                    }
                }
                
            case .playlist(let playlist):
                PlaylistItemView(
                    playlist: playlist,
                    isSelected: {
                        if case .playlist(let selectedPlaylist) = selectedItem {
                            return selectedPlaylist.id == playlist.id
                        }
                        return false
                    }(),
                    onSelect: { selectedItem = .playlist(playlist) },
                    onRename: { onPlaylistRename(playlist) },
                    onDuplicate: { onPlaylistDuplicate(playlist) },
                    onExport: { onPlaylistExport(playlist) },
                    onDelete: { onPlaylistDelete(playlist) },
                    onDrop: { providers in onDrop(providers, playlist) }
                )
                .onDrag {
                    print("🧲 [SidebarDrag] onDrag begin (kind=playlist, id=\(playlist.id))")
                    Task { @MainActor in
                        DragStateManager.shared.beginPlaylistDrag()
                    }
                    return NSItemProvider(object: "playlist:\(playlist.id)" as NSString)
                }
                .onHover { hovering in
                    if hovering {
                        print("🎵 [PlaylistItemView] hover enter for playlist=\(playlist.name)")
                    } else {
                        print("🎵 [PlaylistItemView] hover leave for playlist=\(playlist.name)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            // Apply selection highlight at HierarchicalItemView level for full width
            {
                switch item.type {
                case .playlist(let playlist):
                    if case .playlist(let selectedPlaylist) = selectedItem, selectedPlaylist.id == playlist.id {
                        return RoundedRectangle(cornerRadius: 6)
                            .fill(AppStyle.mainColor.opacity(0.2))
                    } else {
                        return RoundedRectangle(cornerRadius: 6)
                            .fill(Color.clear)
                    }
                case .folder(let folder):
                    if case .folder(let selectedFolder) = selectedItem, selectedFolder.id == folder.id {
                        return RoundedRectangle(cornerRadius: 6)
                            .fill(AppStyle.mainColor.opacity(0.2))
                    } else {
                        return RoundedRectangle(cornerRadius: 6)
                            .fill(Color.clear)
                    }
                }
            }()
        )
    }
    
    private func handleFolderDrop(providers: [NSItemProvider], targetFolder: PlaylistFolder) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                _ = provider.loadObject(ofClass: NSString.self) { object, error in
                    guard let dragData = object as? String else { return }
                    
                    Task { @MainActor in
                        do {
                            if dragData.hasPrefix("playlist:") {
                                let playlistId = String(dragData.dropFirst("playlist:".count))
                                // Validate that playlist exists and is not already in this folder
                                if let playlist = playlistService.playlists.first(where: { $0.id == playlistId }),
                                   playlist.folderId != targetFolder.id {
                                    try await playlistService.movePlaylistToFolder(playlistId: playlistId, folderId: targetFolder.id)
                                }
                            } else if dragData.hasPrefix("folder:") {
                                let folderId = String(dragData.dropFirst("folder:".count))
                                // Validate that folder exists - circular reference checking is handled by PlaylistService
                                if let folder = playlistService.folders.first(where: { $0.id == folderId }),
                                   folderId != targetFolder.id,
                                   folder.parentFolderId != targetFolder.id {
                                    try await playlistService.moveFolderToFolder(folderId: folderId, parentFolderId: targetFolder.id)
                                }
                            }
                        } catch {
                            print("Error handling folder drop: \(error)")
                            // Error handling should be done at the parent level
                        }
                    }
                }
                Task { @MainActor in
                    DragStateManager.shared.reset()
                }
                return true
            }
        }
        return false
    }
}

struct FolderItemView: View {
    let folder: PlaylistFolder
    @ObservedObject var playlistService: PlaylistService
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let onCreateSubfolder: () -> Void
    let onCreatePlaylist: () -> Void
    let draggedOver: Bool
    @ObservedObject private var dragState = DragStateManager.shared
    
    private var isExpanded: Bool {
        playlistService.folderExpandedStates[folder.id] ?? folder.isExpanded
    }
    
    private var hasChildren: Bool {
        let childFolders = playlistService.folders.filter { $0.parentFolderId == folder.id }
        let childPlaylists = playlistService.playlists.filter { $0.folderId == folder.id }
        return !childFolders.isEmpty || !childPlaylists.isEmpty
    }
    
    private var childCount: (folders: Int, playlists: Int) {
        let childFolders = playlistService.folders.filter { $0.parentFolderId == folder.id }
        let childPlaylists = playlistService.playlists.filter { $0.folderId == folder.id }
        return (childFolders.count, childPlaylists.count)
    }
    
    @State private var folderTrackCount: Int = 0
    @State private var folderDuration: TimeInterval = 0
    
    var body: some View {
        HStack(spacing: 8) {
            // Expansion chevron with larger clickable area
            if hasChildren {
                Button(action: toggleExpansion) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 16, height: 16)
                        .padding(.vertical, 2) // Add 2px vertical padding for minimal height increase
                        .contentShape(Rectangle()) // Ensure the entire padded area is clickable
                }
                .buttonStyle(PlainButtonStyle())
            } else {
                // Spacer for alignment when no children
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: 16, height: 20) // Match the size of the button with padding (16 + 2*2 = 20)
            }
            
            // Folder icon
            Image(systemName: "folder")
                .foregroundColor(AppStyle.mainColor)
                .font(.system(size: 14))
                .padding(.leading, -5) // Move 10px to the left
            
            // Folder name and info
            VStack(alignment: .leading, spacing: 2) {
                Text(folder.name)
                    .font(.system(size: 14))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                

            }
            
            Spacer()
        }
        .padding(.vertical, 0)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((draggedOver && dragState.isOrganizationalDrag) ? Color.blue.opacity(0.5) : Color.clear)
        .overlay(
            (draggedOver && dragState.isOrganizationalDrag) ? 
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.blue, lineWidth: 2)
                .animation(.easeInOut(duration: 0.2), value: draggedOver)
            : nil
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onSelect()
        }
        .onChange(of: draggedOver) { newValue in
            print("📦 [FolderItemView] draggedOver=\(newValue) for folder=\(folder.name) | orgDrag=\(dragState.isOrganizationalDrag)")
        }
        .onChange(of: dragState.currentDrag) { _ in
            print("📦 [FolderItemView] drag kind changed to org=\(dragState.isOrganizationalDrag) for folder=\(folder.name)")
        }
        .contextMenu {
            Button("Create Playlist") {
                onCreatePlaylist()
            }
            
            Button("Create Subfolder") {
                onCreateSubfolder()
            }
            
            Divider()
            
            Button("Rename") {
                onRename()
            }
            
            Button("Delete", role: .destructive) {
                onDelete()
            }
        }
        .onAppear {
            loadFolderInfo()
        }
        .onChange(of: playlistService.playlists) { _ in
            loadFolderInfo()
        }
        .onChange(of: playlistService.folders) { _ in
            loadFolderInfo()
        }
    }
    
    private func toggleExpansion() {
        playlistService.folderExpandedStates[folder.id] = !isExpanded
    }
    
    private func loadFolderInfo() {
        Task {
            do {
                let trackIds = try await playlistService.getFolderTrackIds(folderId: folder.id)
                let duration = try await playlistService.getFolderDuration(folderId: folder.id)
                
                await MainActor.run {
                    self.folderTrackCount = trackIds.count
                    self.folderDuration = duration
                }
            } catch {
                print("Error loading folder info: \(error)")
            }
        }
    }
    
    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

struct PlaylistItemView: View {
    let playlist: Playlist
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDuplicate: () -> Void
    let onExport: () -> Void
    let onDelete: () -> Void
    let onDrop: ([NSItemProvider]) -> Bool
    
    @State private var scale: CGFloat = 1.0
    @State private var localDraggedOver: Bool = false
    @ObservedObject private var dragState = DragStateManager.shared
    
    private var showDropHighlight: Bool {
        localDraggedOver && !dragState.isOrganizationalDrag
    }
    
    var body: some View {
        HStack(spacing: 8) {
            // Playlist icon
            Image(systemName: "music.note.list")
                .font(.system(size: 14))
                .foregroundColor(AppStyle.mainColor)
            
            // Playlist info
            VStack(alignment: .leading, spacing: 0) {
                Text(playlist.name)
                    .font(.body)
                    .lineLimit(1)
                
                HStack {
                    Text("\(playlist.trackIds.count) tracks")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    if playlist.duration > 0 {
                        Text("•")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text(playlist.formattedDuration)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            showDropHighlight ? Color.green.opacity(0.2) : Color.clear
        )
        .overlay(
            showDropHighlight ?
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.green, lineWidth: 2)
                .animation(.easeInOut(duration: 0.2), value: showDropHighlight)
            : nil
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onSelect()
        }
        .scaleEffect(scale)
        .background(
            TrackDropTarget(
                isTargeted: $localDraggedOver,
                // Playlists accept track drops only; organizational moves use folder (or root) drop targets.
                accepts: { !DragStateManager.shared.isOrganizationalDrag },
                onDrop: { providers in
                    let result = onDrop(providers)
                    if result {
                        triggerBounceAnimation()
                    }
                    return result
                }
            )
        )
        .contextMenu {
            Button("Rename") {
                onRename()
            }
            
            Button("Duplicate") {
                onDuplicate()
            }
            
            Button("Export") {
                onExport()
            }
            
            Divider()
            
            Button("Delete", role: .destructive) {
                onDelete()
            }
        }
        .offset(x:18)
    }
    
    private func triggerBounceAnimation() {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.6, blendDuration: 0)) {
            scale = 1.15
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            withAnimation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0)) {
                scale = 1.0
            }
        }
    }
}

struct CSVExportDocument: FileDocument {
    let playlist: Playlist?
    let playlistService: PlaylistService
    
    init(playlist: Playlist?, playlistService: PlaylistService) {
        self.playlist = playlist
        self.playlistService = playlistService
    }
    
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    
    init(configuration: ReadConfiguration) throws {
        playlist = nil
        playlistService = PlaylistService()
    }
    
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let playlist = playlist else {
            return FileWrapper(regularFileWithContents: Data())
        }
        
        // Generate CSV content using the playlist service
        let csvContent = generateCSVContent(for: playlist)
        return FileWrapper(regularFileWithContents: csvContent.data(using: .utf8) ?? Data())
    }
    
    private func generateCSVContent(for playlist: Playlist) -> String {
        // For now, create a simple CSV with just the track paths
        // The actual CSV generation with full metadata is handled in PlaylistService.exportPlaylistCSV
        var csv = "Title,Artist,Album,Album Artist,Composer,Genre,Year,Track Number,Disc Number,BPM,Relative Path,Duration,Rating,Comment,Tags,Date Added\n"
        
        for trackId in playlist.trackIds {
            csv += "\"\(trackId)\",,,,,,,,,,,,,,\n"
        }
        
        return csv
    }
}

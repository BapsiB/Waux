import SwiftUI
import UniformTypeIdentifiers
import AppKit

private let folderHierarchyIndentPerDepth: CGFloat = 16
private let folderHierarchyWaveformMinInner: CGFloat = 48

struct FolderHierarchyTable: View {
    let rows: [FolderHierarchyTableRow]
    @Binding var selectedRowIds: Set<String>
    @Binding var sortOrder: [KeyPathComparator<FolderHierarchyTableRow>]
    @Binding var visibleColumns: Set<TrackColumn>
    @Binding var columnWidths: [TrackColumn: CGFloat]
    @Binding var isTextFieldFocused: Bool
    @FocusState var isTableFocused: Bool
    @ObservedObject var audioService: AudioService
    @ObservedObject var metadataManager: TrackMetadataManager
    let waveformServiceHolder: WaveformServiceHolder
    let collectionService: CollectionService
    @ObservedObject var folderManager: FolderHierarchyManager
    let onColumnWidthChange: () -> Void
    let onKeyPressBackspace: () -> Void

    var body: some View {
        // Rows are selected, double-clicked and dragged by the table itself (see
        // `FolderHierarchySelectionView` for double-click and click-to-edit); cells only keep
        // gestures for their own controls (chevron, stars, tags, waveform).
        Table(of: FolderHierarchyTableRow.self, selection: $selectedRowIds, sortOrder: $sortOrder) {
            TableColumn("Waveform", value: \.waveformPointCount) { row in
                waveformCell(for: row)
            }
            .width(min: 120, ideal: columnWidths[.waveformData] ?? 160, max: 200)

            TableColumn("Title", value: \.titleSort) { row in
                titleCell(for: row)
            }
            .width(min: 150, ideal: columnWidths[.title] ?? 250)

            TableColumn("Artist", value: \.artistSort) { row in
                artistCell(for: row)
            }
            .width(min: 100, ideal: columnWidths[.artist] ?? 150)

            TableColumn("Album", value: \.albumSort) { row in
                albumCell(for: row)
            }
            .width(min: 100, ideal: columnWidths[.album] ?? 120)

            TableColumn("Duration", value: \.formattedDurationSort) { row in
                durationCell(for: row)
            }
            .width(min: 5, ideal: 10, max: 80)

            TableColumn("Rating", value: \.ratingSort) { row in
                ratingCell(for: row)
            }
            .width(min: 60, ideal: columnWidths[.rating] ?? 70, max: 100)

            TableColumn("Date Added", value: \.dateAddedSortValue) { row in
                dateAddedCell(for: row)
            }
            .width(min: 120, ideal: columnWidths[.dateAdded] ?? 140)

            TableColumn("Composer", value: \.composerSort) { row in
                composerCell(for: row)
            }
            .width(min: 100, ideal: columnWidths[.composer] ?? 150)

            TableColumn("Tags", value: \.generalTagsCount) { row in
                tagsCell(for: row)
            }
            .width(min: 120, ideal: columnWidths[.generalTags] ?? 200, max: 600)
        } rows: {
            FolderHierarchyTableRows(items: rows)
        }
        .tableStyle(.bordered)
        .focusable()
        .focused($isTableFocused)
        .background(TableWidthObserver(columnWidths: $columnWidths, onWidthChange: onColumnWidthChange))
        .onDeleteCommand {
            if !isTextFieldFocused && isTableFocused && !selectedRowIds.isEmpty {
                onKeyPressBackspace()
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isTableFocused = true
            }
        }
    }

    /// Chevron only: toggle expand/collapse when the folder has children; ⌘ toggles the row in the selection.
    private func handleFolderDisclosureTap(row: FolderHierarchyTableRow, folder: FolderNode) {
        let rowId = row.id
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags.contains(.command) {
            if selectedRowIds.contains(rowId) {
                selectedRowIds.remove(rowId)
            } else {
                selectedRowIds.insert(rowId)
            }
            if folder.hasChildren {
                folderManager.toggleExpansion(for: folder.path)
            }
            return
        }

        if flags.contains(.shift) {
            selectedRowIds = [rowId]
            if folder.hasChildren {
                folderManager.toggleExpansion(for: folder.path)
            }
            return
        }

        selectedRowIds = [rowId]
        if folder.hasChildren {
            folderManager.toggleExpansion(for: folder.path)
        }
    }

    // MARK: - Cells

    @ViewBuilder
    private func waveformCell(for row: FolderHierarchyTableRow) -> some View {
        let baseW = columnWidths[.waveformData] ?? 160
        let innerCap = max(folderHierarchyWaveformMinInner, baseW - CGFloat(row.depth) * folderHierarchyIndentPerDepth)

        switch row.kind {
        case .folder(let folder):
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: CGFloat(row.depth) * folderHierarchyIndentPerDepth)

                if folder.hasChildren {
                    Image(systemName: folderManager.isExpanded(folder.path) ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                        .help("Show or hide folder contents")
                        .onTapGesture { handleFolderDisclosureTap(row: row, folder: folder) }
                } else {
                    Color.clear
                        .frame(width: 14, height: 14)
                }

                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .foregroundColor(AppStyle.mainColor)
                        .font(.system(size: 14))
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .help(folder.displayName)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .track(let track):
            HStack(spacing: 4) {
                Color.clear.frame(width: CGFloat(row.depth) * folderHierarchyIndentPerDepth)
                let p = WaveformColumn.playbackParameters(track: track, audioService: audioService)
                WaveformColumn(
                    track: track,
                    playbackProgress: p.progress,
                    isPlayingThisTrack: p.isPlayingThisTrack,
                    highDetailWaveform: p.highDetailWaveform,
                    audioService: audioService,
                    waveformServiceHolder: waveformServiceHolder,
                    collectionService: collectionService,
                    slot: waveformServiceHolder.waveformStore.slot(
                        for: track.id ?? -1,
                        loadIfNeeded: track.waveformStatus == .ready
                    )
                )
                .id("waveform-\(track.id ?? -1)")
                .frame(maxWidth: innerCap)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func titleCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder(let folder):
            HStack(spacing: 6) {
                Text(folder.displayName)
                    .font(.system(size: 13))
                    .fontWeight(.medium)
                    .lineLimit(1)
                if !folder.tracks.isEmpty {
                    Text("(\(folder.tracks.count))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 2)
            .background(rowBackground(for: row))

        case .track(let track):
            if let tid = track.id {
                EditableTrackCell(
                    text: track.title,
                    trackId: track.id,
                    property: "title",
                    isSelected: selectedRowIds.contains(row.id),
                    metadataManager: metadataManager
                )
                .padding(.vertical, 2)
                .background(rowBackground(for: row))
            }
        }
    }

    @ViewBuilder
    private func artistCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("—")
                .foregroundColor(.secondary)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            EditableTrackCell(
                text: track.artist,
                trackId: track.id,
                property: "artist",
                isSelected: selectedRowIds.contains(row.id),
                metadataManager: metadataManager
            )
            .padding(.vertical, 2)
            .background(rowBackground(for: row))
        }
    }

    @ViewBuilder
    private func albumCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("—")
                .foregroundColor(.secondary)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            EditableTrackCell(
                text: track.album,
                trackId: track.id,
                property: "album",
                isSelected: selectedRowIds.contains(row.id),
                metadataManager: metadataManager
            )
            .padding(.vertical, 2)
            .background(rowBackground(for: row))
        }
    }

    @ViewBuilder
    private func durationCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("")
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            Text(track.formattedDuration)
                .padding(.vertical, 2)
                .background(rowBackground(for: row))
        }
    }

    @ViewBuilder
    private func ratingCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("—")
                .foregroundColor(.secondary)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            if let trackId = track.id {
                InteractiveStarRating_New(
                    trackId: trackId,
                    rating: metadataManager.getTrack(id: trackId)?.rating ?? track.rating,
                    metadataManager: metadataManager
                )
                .padding(.vertical, 2)
                .background(rowBackground(for: row))
            }
        }
    }

    @ViewBuilder
    private func dateAddedCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("—")
                .foregroundColor(.secondary)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            Text(track.formattedDateAdded)
                .padding(.vertical, 2)
                .background(rowBackground(for: row))
        }
    }

    @ViewBuilder
    private func composerCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("—")
                .foregroundColor(.secondary)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            EditableTrackCell(
                text: track.composerText,
                trackId: track.id,
                property: "composer",
                isSelected: selectedRowIds.contains(row.id),
                metadataManager: metadataManager
            )
            .padding(.vertical, 2)
            .background(rowBackground(for: row))
        }
    }

    @ViewBuilder
    private func tagsCell(for row: FolderHierarchyTableRow) -> some View {
        switch row.kind {
        case .folder:
            Text("—")
                .foregroundColor(.secondary)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .track(let track):
            if let trackId = track.id {
                InteractiveTagsView_New(
                    trackId: trackId,
                    tags: metadataManager.getTrack(id: trackId)?.generalTags ?? track.generalTags,
                    metadataManager: metadataManager,
                    isTextFieldFocused: $isTextFieldFocused
                )
                .padding(.vertical, 2)
                .background(rowBackground(for: row))
            }
        }
    }

    private func rowBackground(for row: FolderHierarchyTableRow) -> Color {
        guard selectedRowIds.contains(row.id) else { return Color.clear }
        return AppStyle.secondaryColor.opacity(0.1)
    }
}

/// `FolderHierarchyTable`'s rows, each draggable. Its own `Equatable` type so playback ticks and
/// selection changes (which re-run the table's body) don't re-diff every row's `.itemProvider`.
struct FolderHierarchyTableRows: TableRowContent, Equatable {
    let items: [FolderHierarchyTableRow]

    var tableRowBody: some TableRowContent<FolderHierarchyTableRow> {
        ForEach(items) { row in
            TableRow(row)
                .itemProvider { Self.dragItemProvider(for: row) }
        }
    }

    /// Drag item for one row. The table calls this for every selected row when a drag starts
    /// (and on mouse-down), so it stays cheap: a folder row's paths are listed only on drop.
    private static func dragItemProvider(for row: FolderHierarchyTableRow) -> NSItemProvider? {
        switch row.kind {
        case .folder(let folder):
            // In-app only (playlists), as before: no file URLs for a whole folder tree.
            return TrackDragItemProvider.makeLazyPathList { folder.allTracks.map(\.path) }
        case .track(let track):
            return TrackDragItemProvider.make(for: [track])
        }
    }
}

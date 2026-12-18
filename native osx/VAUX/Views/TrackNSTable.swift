import SwiftUI
import AppKit
import Combine

/// The main track list: a view-based `NSTableView` with reusable cells and a fixed row height,
/// fed by `TrackListRowsModel.rows`.
///
/// SwiftUI's `Table` re-hosts and measures every visible cell on each change (~200 ms per view
/// switch) and removes rows at a cost that grows faster than linearly (50k → 100 rows: ~2.4 s).
/// Here a new rows array updates the row count (free with a fixed row height) and configures
/// the cells the table already holds, whatever the row count.
///
/// - Rows are positional; cells are configured from their row on every reuse.
/// - Selection is by `TrackDisplayItem.ID`, through `selectedTracks`.
/// - Header clicks write `sortOrder` with the same key paths and comparators as SwiftUI's
///   `TableColumn(_:value:)`, so `TrackSortSpec` recognises them.
/// - Text columns are AppKit (title, artist and album edit inline: click a selected row's text);
///   waveform, rating and tags host their SwiftUI views in reused `NSHostingView`s.
struct TrackNSTable: NSViewRepresentable {
    let displayItems: [TrackDisplayItem]
    @Binding var selectedTracks: Set<TrackDisplayItem.ID>
    @Binding var sortOrder: [KeyPathComparator<TrackDisplayItem>]
    @Binding var visibleColumns: Set<TrackColumn>
    @Binding var columnWidths: [TrackColumn: CGFloat]
    @Binding var isTextFieldFocused: Bool
    /// Groups, for the main-track marks of group members.
    let groups: [TrackGroup]
    let audioService: AudioService
    let metadataManager: TrackMetadataManager
    let waveformServiceHolder: WaveformServiceHolder
    let collectionService: CollectionService
    /// Receives the table, for saving and restoring the scroll position per view.
    let locator: TrackTableLocator
    let onKeyPressBackspace: () -> Void
    let onKeyPressSpace: () -> Void
    let onColumnWidthChange: () -> Void
    let onGroupToggle: (String) -> Void
    let onRowDoubleClick: (Track) -> Void
    /// Menu for the selected rows (right click on a row; the clicked row is selected first).
    let rowMenu: (Set<TrackDisplayItem.ID>) -> NSMenu?
    /// Column visibility menu (right click on the header or below the rows).
    let columnMenu: () -> NSMenu

    static let rowHeight: CGFloat = 43

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = TrackListTableView()
        table.coordinator = coordinator
        table.style = .fullWidth
        table.usesAutomaticRowHeights = false
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 3, height: 0)
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.allowsTypeSelect = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.headerView = TrackListHeaderView()
        for column in TrackColumn.trackListTableColumns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            col.title = column.displayName
            let spec = Coordinator.columnSpec(column)
            col.minWidth = spec.min
            col.maxWidth = spec.max
            col.width = min(max(columnWidths[column] ?? spec.ideal, spec.min), spec.max)
            col.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            col.isHidden = !Coordinator.isVisible(column, in: visibleColumns)
            table.addTableColumn(col)
        }
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        table.sortDescriptors = Coordinator.descriptors(for: sortOrder)
        coordinator.table = table
        coordinator.appliedSortOrder = sortOrder
        coordinator.appliedVisibleColumns = visibleColumns
        coordinator.observe()
        locator.explicitTable = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        // Keyboard focus on the list once it is in a window (space plays, delete removes).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak table] in
            guard let table, let window = table.window else { return }
            if !(window.firstResponder is NSText) { window.makeFirstResponder(table) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        locator.explicitTable = coordinator.table
        coordinator.update()
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.cancellables.removeAll()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        var parent: TrackNSTable
        weak var table: TrackListTableView?
        private(set) var items: [TrackDisplayItem] = []
        private var appliedSelection: Set<TrackDisplayItem.ID> = []
        var appliedSortOrder: [KeyPathComparator<TrackDisplayItem>] = []
        var appliedVisibleColumns: Set<TrackColumn> = []
        private var appliedWidths: [TrackColumn: CGFloat] = [:]
        private var appliedGroups: [TrackGroup] = []
        /// Main track id per group id (member rows mark it).
        private var mainTrackByGroup: [String: Int] = [:]
        /// Set while this coordinator changes the table, so delegate callbacks are not echoed back.
        private var isApplying = false
        var cancellables = Set<AnyCancellable>()
        private var isVisibleRefreshScheduled = false
        private var widthSaveWork: DispatchWorkItem?

        /// Inline edits saved here and not yet in the rows (saving is async): shown instead of
        /// the row's text while the row still has the text they replaced.
        private struct EditKey: Hashable { let trackId: Int; let property: String }
        private var pendingEdits: [EditKey: (value: String, replaced: String)] = [:]
        /// The value a field showed when its editing began (Escape restores it).
        private var editingOriginal: String?

        init(parent: TrackNSTable) { self.parent = parent }

        func observe() {
            // Optimistic rating and tag edits live in the metadata manager until saved.
            parent.metadataManager.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleVisibleRefresh() } }
                .store(in: &cancellables)
        }

        // MARK: Updates from SwiftUI

        func update() {
            guard let table else { return }
            isApplying = true
            defer { isApplying = false }
            let newItems = parent.displayItems
            let rowsChanged = !Self.sameStorage(items, newItems)
            if rowsChanged {
                // An inline edit belongs to the old rows: commit it while they are still here.
                if let editor = table.window?.firstResponder as? NSView, editor.isDescendant(of: table) {
                    table.window?.makeFirstResponder(table)
                }
                let oldCount = items.count
                items = newItems
                // With a fixed row height the row count costs nothing, so growing or shrinking
                // by 50k rows is as cheap as by 10. The visible cells are configured in place:
                // `reloadData()` would take every row view out of the window and back, and each
                // hosted SwiftUI cell redoes its window setup (~40% of a switch).
                if oldCount != newItems.count { table.noteNumberOfRowsChanged() }
                reconfigureVisibleRows()
            }
            if !Self.sameStorage(appliedGroups, parent.groups) {
                appliedGroups = parent.groups
                let main = Dictionary(parent.groups.map { ($0.id, $0.mainTrackId) }, uniquingKeysWith: { a, _ in a })
                if main != mainTrackByGroup {
                    mainTrackByGroup = main
                    if !rowsChanged { reconfigureVisibleRows() }
                }
            }
            let selection = parent.selectedTracks
            if rowsChanged || selection != appliedSelection {
                applySelection(selection, to: table)
            }
            if parent.sortOrder != appliedSortOrder {
                appliedSortOrder = parent.sortOrder
                let descriptors = Self.descriptors(for: parent.sortOrder)
                if descriptors != table.sortDescriptors { table.sortDescriptors = descriptors }
            }
            if parent.visibleColumns != appliedVisibleColumns {
                appliedVisibleColumns = parent.visibleColumns
                for col in table.tableColumns {
                    guard let column = TrackColumn(rawValue: col.identifier.rawValue) else { continue }
                    let hidden = !Self.isVisible(column, in: parent.visibleColumns)
                    if col.isHidden != hidden { col.isHidden = hidden }
                }
            }
            if parent.columnWidths != appliedWidths {
                // Saved widths arrive after the table is made (preferences load on appear).
                appliedWidths = parent.columnWidths
                for col in table.tableColumns {
                    guard let column = TrackColumn(rawValue: col.identifier.rawValue),
                          let saved = parent.columnWidths[column] else { continue }
                    // A width saved before a column's minimum grew is raised to the minimum.
                    let width = min(max(saved, col.minWidth), col.maxWidth)
                    guard abs(col.width - width) > 1 else { continue }
                    col.width = width
                }
            }
        }

        private func applySelection(_ selection: Set<TrackDisplayItem.ID>, to table: NSTableView) {
            appliedSelection = selection
            var indexes = IndexSet()
            if !selection.isEmpty {
                var found = 0
                for (row, item) in items.enumerated() where selection.contains(item.id) {
                    indexes.insert(row)
                    found += 1
                    if found == selection.count { break }
                }
            }
            if indexes != table.selectedRowIndexes {
                table.selectRowIndexes(indexes, byExtendingSelection: false)
            }
        }

        /// Same array storage (copy-on-write): nothing changed. O(1).
        static func sameStorage<T>(_ a: [T], _ b: [T]) -> Bool {
            guard a.count == b.count else { return false }
            return a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in pa.baseAddress == pb.baseAddress } }
        }

        /// Visible cells read current values (an optimistic rating or tag edit) on the next turn.
        private func scheduleVisibleRefresh() {
            guard !isVisibleRefreshScheduled else { return }
            isVisibleRefreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isVisibleRefreshScheduled = false
                self.reconfigureVisibleRows()
            }
        }

        /// Configures every row the table holds (visible ones and those it prepared around them)
        /// from `items`, in place: the views stay in the window (no re-hosting), and an inline
        /// editor or a hovered SwiftUI cell keeps its state. Rows the table has no view for yet
        /// are configured when it asks for them.
        private func reconfigureVisibleRows() {
            guard let table else { return }
            let columns = table.tableColumns.map { TrackColumn(rawValue: $0.identifier.rawValue) }
            table.enumerateAvailableRowViews { rowView, row in
                guard row >= 0, row < self.items.count else { return }
                (rowView as? TrackListRowView)?.style = self.rowStyle(for: self.items[row])
                for (index, column) in columns.enumerated() {
                    guard let view = rowView.view(atColumn: index) as? NSView else { continue }
                    self.configure(view, column: column, row: row)
                }
            }
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        /// One item per row; the drag carries every selected row's item. A group member whose
        /// container is also selected is left out, so the drag carries that group once.
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard row < items.count else { return nil }
            let item = items[row]
            if case .groupMember(_, let groupId) = item,
               let containerRow = items.firstIndex(where: { $0.id == TrackDisplayItem.containerId(groupId: groupId) }),
               tableView.selectedRowIndexes.contains(row), tableView.selectedRowIndexes.contains(containerRow) {
                return nil
            }
            return TrackDragItemProvider.makePasteboardItem(for: item.track)
        }

        // MARK: Delegate: cells

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("trackRow")
            let rowView = (tableView.makeView(withIdentifier: id, owner: nil) as? TrackListRowView) ?? {
                let view = TrackListRowView()
                view.identifier = id
                return view
            }()
            if row < items.count { rowView.style = rowStyle(for: items[row]) }
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, row < items.count,
                  let column = TrackColumn(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let view: NSView
            switch column {
            case .waveformData:
                view = hostingCell(tableView, id: "waveform", root: waveformRoot(row))
            case .rating:
                view = hostingCell(tableView, id: "rating", root: ratingRoot(row))
            case .generalTags:
                view = hostingCell(tableView, id: "tags", root: tagsRoot(row))
            case .title:
                view = reusable(tableView, id: "title") { TrackTitleCellView(delegate: self) }
            case .artist, .album:
                view = reusable(tableView, id: "editableText") { TrackTextCellView(editableBy: self) }
            case .duration, .dateAdded:
                view = reusable(tableView, id: "text") { TrackTextCellView(editableBy: nil) }
            case .type:
                view = reusable(tableView, id: "type") { TrackTypeCellView() }
            default:
                return nil
            }
            configure(view, column: column, row: row)
            return view
        }

        private func reusable<V: NSView>(_ tableView: NSTableView, id: String, make: () -> V) -> V {
            let identifier = NSUserInterfaceItemIdentifier(id)
            if let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? V { return view }
            let view = make()
            view.identifier = identifier
            return view
        }

        private func hostingCell<Root: View>(_ tableView: NSTableView, id: String, root: Root) -> NSView {
            let identifier = NSUserInterfaceItemIdentifier(id)
            if let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? HostingCellView<Root> {
                return cell
            }
            let cell = HostingCellView(rootView: root)
            cell.identifier = identifier
            return cell
        }

        private func configure(_ view: NSView, column: TrackColumn?, row: Int) {
            guard let column, row < items.count else { return }
            let item = items[row]
            let track = item.track
            switch column {
            case .waveformData:
                guard let cell = view as? HostingCellView<TrackWaveformCellRoot> else { return }
                cell.host.rootView = waveformRoot(row)
                cell.toolTip = tooltip(for: item)
            case .rating:
                (view as? HostingCellView<TrackRatingCellRoot>)?.host.rootView = ratingRoot(row)
            case .generalTags:
                (view as? HostingCellView<TrackTagsCellRoot>)?.host.rootView = tagsRoot(row)
            case .title:
                guard let cell = view as? TrackTitleCellView else { return }
                cell.configure(item, title: displayed(track, "title", track.title),
                               isMainTrack: isMainTrack(item), onToggle: { [weak self] groupId in
                                   self?.parent.onGroupToggle(groupId)
                               })
            case .artist:
                (view as? TrackTextCellView)?.configure(text: displayed(track, "artist", track.artist), property: "artist")
            case .album:
                (view as? TrackTextCellView)?.configure(text: displayed(track, "album", track.album), property: "album")
            case .duration:
                (view as? TrackTextCellView)?.configure(text: track.formattedDuration, property: nil)
            case .dateAdded:
                (view as? TrackTextCellView)?.configure(text: track.formattedDateAdded, property: nil)
            case .type:
                (view as? TrackTypeCellView)?.configure(track.sourceType)
            default:
                break
            }
        }

        private func waveformRoot(_ row: Int) -> TrackWaveformCellRoot {
            TrackWaveformCellRoot(track: items[row].track, audioService: parent.audioService,
                                  waveformServiceHolder: parent.waveformServiceHolder,
                                  collectionService: parent.collectionService)
        }

        private func ratingRoot(_ row: Int) -> TrackRatingCellRoot {
            let track = items[row].track
            let id = track.id ?? -1
            // Includes an optimistic rating not yet saved to the collection.
            return TrackRatingCellRoot(trackId: id, rating: parent.metadataManager.getTrack(id: id)?.rating ?? track.rating,
                                       metadataManager: parent.metadataManager)
        }

        private func tagsRoot(_ row: Int) -> TrackTagsCellRoot {
            let track = items[row].track
            let id = track.id ?? -1
            // Includes optimistic tag edits not yet saved to the collection.
            return TrackTagsCellRoot(trackId: id, tags: parent.metadataManager.getTrack(id: id)?.generalTags ?? track.generalTags,
                                     metadataManager: parent.metadataManager, isTextFieldFocused: parent.$isTextFieldFocused)
        }

        private func rowStyle(for item: TrackDisplayItem) -> TrackListRowView.Style {
            switch item {
            case .individual: return .plain
            case .container: return .container
            case .groupMember: return isMainTrack(item) ? .mainMember : .member
            }
        }

        private func isMainTrack(_ item: TrackDisplayItem) -> Bool {
            guard case .groupMember(let track, let groupId) = item else { return false }
            return mainTrackByGroup[groupId] == track.id
        }

        private func tooltip(for item: TrackDisplayItem) -> String {
            switch item {
            case .container(let grouped):
                return "Track Group: \(grouped.title) (\(grouped.trackCount) tracks)"
            case .groupMember(let track, _):
                return isMainTrack(item) ? "Main track in group: \(track.title)" : "Group member: \(track.title)"
            case .individual(let track):
                return "Individual track: \(track.title)"
            }
        }

        private func displayed(_ track: Track, _ property: String, _ text: String) -> String {
            guard let id = track.id else { return text }
            let key = EditKey(trackId: id, property: property)
            guard let pending = pendingEdits[key] else { return text }
            if pending.replaced == text { return pending.value }
            pendingEdits[key] = nil // the row has the saved value (or another one) now
            return text
        }

        // MARK: Delegate: selection, sorting, columns

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplying, let table else { return }
            var ids = Set<TrackDisplayItem.ID>()
            for row in table.selectedRowIndexes where row < items.count { ids.insert(items[row].id) }
            appliedSelection = ids
            if parent.selectedTracks != ids { parent.selectedTracks = ids }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isApplying else { return }
            let order = tableView.sortDescriptors.compactMap(Self.comparator(for:))
            appliedSortOrder = order
            if parent.sortOrder != order { parent.sortOrder = order }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard !isApplying, let table else { return }
            // Saved once the resize settles (the notification comes for every step of a drag).
            widthSaveWork?.cancel()
            let work = DispatchWorkItem { [weak self, weak table] in
                guard let self, let table else { return }
                var widths = self.parent.columnWidths
                for col in table.tableColumns {
                    guard let column = TrackColumn(rawValue: col.identifier.rawValue) else { continue }
                    if abs((widths[column] ?? 0) - col.width) > 1 { widths[column] = col.width }
                }
                guard widths != self.parent.columnWidths else { return }
                self.appliedWidths = widths
                self.parent.columnWidths = widths
                self.parent.onColumnWidthChange()
            }
            widthSaveWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, table.clickedRow >= 0, table.clickedRow < items.count else { return }
            parent.onRowDoubleClick(items[table.clickedRow].track)
        }

        // MARK: Context menus and keys (from `TrackListTableView`)

        func menu(forRow row: Int) -> NSMenu? {
            guard let table else { return nil }
            guard row >= 0, row < items.count else { return parent.columnMenu() }
            if !table.isRowSelected(row) {
                // A right click on an unselected row acts on that row alone (as in Finder).
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            return parent.rowMenu(appliedSelection)
        }

        func columnMenu() -> NSMenu { parent.columnMenu() }

        func keyPressSpace() { parent.onKeyPressSpace() }
        func keyPressDelete() { if !appliedSelection.isEmpty { parent.onKeyPressBackspace() } }

        // MARK: Inline editing (title, artist, album)

        func controlTextDidBeginEditing(_ obj: Notification) {
            editingOriginal = (obj.object as? NSTextField)?.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)), let original = editingOriginal {
                // Escape: put the old text back and stop editing.
                control.stringValue = original
                editingOriginal = nil
                control.window?.makeFirstResponder(table)
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField, let table else { return }
            defer { editingOriginal = nil }
            let row = table.row(for: field)
            guard row >= 0, row < items.count, let property = Self.editedProperty(of: field),
                  let trackId = items[row].track.id else { return }
            let track = items[row].track
            let current: String
            switch property {
            case "title": current = track.title
            case "artist": current = track.artist
            case "album": current = track.album
            default: return
            }
            let value = field.stringValue
            let shown = displayed(track, property, current)
            guard value != shown else { return }
            pendingEdits[EditKey(trackId: trackId, property: property)] = (value, current)
            let manager = parent.metadataManager
            Task { @MainActor in
                try? await manager.updateTrackMetadata(trackId: trackId, updates: [property: value])
            }
        }

        private static func editedProperty(of field: NSTextField) -> String? {
            (field as? TrackEditableTextField)?.property
        }

        // MARK: Columns and sorting

        struct ColumnSpec { let min: CGFloat; let ideal: CGFloat; let max: CGFloat }

        /// Same sizes as the SwiftUI columns had.
        static func columnSpec(_ column: TrackColumn) -> ColumnSpec {
            let open = CGFloat.greatestFiniteMagnitude
            switch column {
            case .waveformData: return ColumnSpec(min: 120, ideal: 160, max: 200)
            case .title: return ColumnSpec(min: 150, ideal: 250, max: open)
            case .artist: return ColumnSpec(min: 100, ideal: 150, max: open)
            case .album: return ColumnSpec(min: 100, ideal: 120, max: open)
            case .duration: return ColumnSpec(min: 5, ideal: 60, max: 80)
            case .rating:
                // Never narrower than the five stars, so none is clipped.
                let stars = ceil(InteractiveStarRating_New.fittingWidth)
                return ColumnSpec(min: stars, ideal: stars + 4, max: stars + 40)
            case .dateAdded: return ColumnSpec(min: 120, ideal: 140, max: open)
            case .generalTags: return ColumnSpec(min: 120, ideal: 200, max: 600)
            case .type: return ColumnSpec(min: 72, ideal: 100, max: 160)
            default: return ColumnSpec(min: 60, ideal: 100, max: open)
            }
        }

        /// Title and waveform are always shown.
        static func isVisible(_ column: TrackColumn, in visible: Set<TrackColumn>) -> Bool {
            column == .title || column == .waveformData || visible.contains(column)
        }

        /// The comparator SwiftUI's `TableColumn(_:value:)` makes for each column (strings use
        /// `.localizedStandard`), so `TrackSortSpec` and saved sort orders keep working.
        static func comparator(for descriptor: NSSortDescriptor) -> KeyPathComparator<TrackDisplayItem>? {
            guard let key = descriptor.key, let column = TrackColumn(rawValue: key) else { return nil }
            let order: SortOrder = descriptor.ascending ? .forward : .reverse
            switch column {
            case .waveformData: return KeyPathComparator(\TrackDisplayItem.track.waveformPointCount, order: order)
            case .title: return KeyPathComparator(\TrackDisplayItem.track.title, comparator: .localizedStandard, order: order)
            case .artist: return KeyPathComparator(\TrackDisplayItem.track.artist, comparator: .localizedStandard, order: order)
            case .album: return KeyPathComparator(\TrackDisplayItem.track.album, comparator: .localizedStandard, order: order)
            case .duration: return KeyPathComparator(\TrackDisplayItem.track.formattedDuration, comparator: .localizedStandard, order: order)
            case .rating: return KeyPathComparator(\TrackDisplayItem.track.rating, order: order)
            case .dateAdded: return KeyPathComparator(\TrackDisplayItem.track.dateAddedSortValue, order: order)
            case .generalTags: return KeyPathComparator(\TrackDisplayItem.track.generalTags.count, order: order)
            case .type: return KeyPathComparator(\TrackDisplayItem.track.sourceType.rawValue, comparator: .localizedStandard, order: order)
            default: return nil
            }
        }

        private static let columnByKeyPath: [(PartialKeyPath<TrackDisplayItem>, TrackColumn)] = [
            (\TrackDisplayItem.track.waveformPointCount, .waveformData),
            (\TrackDisplayItem.track.title, .title),
            (\TrackDisplayItem.track.artist, .artist),
            (\TrackDisplayItem.track.album, .album),
            (\TrackDisplayItem.track.formattedDuration, .duration),
            (\TrackDisplayItem.track.rating, .rating),
            (\TrackDisplayItem.track.dateAddedSortValue, .dateAdded),
            (\TrackDisplayItem.track.generalTags.count, .generalTags),
            (\TrackDisplayItem.track.sourceType.rawValue, .type),
        ]

        static func descriptors(for order: [KeyPathComparator<TrackDisplayItem>]) -> [NSSortDescriptor] {
            order.compactMap { comparator in
                guard let column = columnByKeyPath.first(where: { $0.0 == comparator.keyPath })?.1 else { return nil }
                return NSSortDescriptor(key: column.rawValue, ascending: comparator.order == .forward)
            }
        }
    }
}

// MARK: - Table, header and rows

/// The track list's table: keys and context menus go to its coordinator.
final class TrackListTableView: NSTableView {
    weak var coordinator: TrackNSTable.Coordinator?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers.isEmpty {
            switch event.keyCode {
            case 49: // space: play / pause
                coordinator?.keyPressSpace()
                return
            case 117: // forward delete (backspace is handled by the list's key monitor)
                coordinator?.keyPressDelete()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return coordinator?.menu(forRow: row)
    }
}

/// Header with the column visibility menu.
final class TrackListHeaderView: NSTableHeaderView {
    override func menu(for event: NSEvent) -> NSMenu? {
        (tableView as? TrackListTableView)?.coordinator?.columnMenu()
    }
}

/// Row background for group rows (containers tinted with the accent colour, members grey,
/// the main member yellow).
final class TrackListRowView: NSTableRowView {
    enum Style { case plain, container, member, mainMember }

    var style: Style = .plain {
        didSet { if style != oldValue { needsDisplay = true } }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        let (fill, stroke, radius): (NSColor, NSColor, CGFloat)
        switch style {
        case .plain:
            return
        case .container:
            (fill, stroke, radius) = (.controlAccentColor.withAlphaComponent(0.12), .controlAccentColor.withAlphaComponent(0.25), 6)
        case .member:
            (fill, stroke, radius) = (.secondaryLabelColor.withAlphaComponent(0.08), .secondaryLabelColor.withAlphaComponent(0.2), 4)
        case .mainMember:
            (fill, stroke, radius) = (.systemYellow.withAlphaComponent(0.15), .systemYellow.withAlphaComponent(0.3), 4)
        }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        stroke.setStroke()
        path.lineWidth = style == .container ? 1 : 0.5
        path.stroke()
    }
}

// MARK: - Cells

/// A reusable cell hosting SwiftUI content; reuse swaps `rootView`.
final class HostingCellView<Root: View>: NSTableCellView {
    let host: NSHostingView<Root>

    init(rootView: Root) {
        host = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        // The row height is fixed: the hosted view never needs to report a size.
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Text field that edits a track property; the table starts editing when a selected row's
/// field is clicked.
final class TrackEditableTextField: NSTextField {
    var property: String?
}

/// One line of text, vertically centred; editable when it shows an editable property.
final class TrackTextCellView: NSTableCellView {
    private let field = TrackEditableTextField(labelWithString: "")

    init(editableBy delegate: NSTextFieldDelegate?) {
        super.init(frame: .zero)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        field.cell?.usesSingleLineMode = true
        if let delegate {
            field.isEditable = true
            field.delegate = delegate
            field.focusRingType = .none
        }
        addSubview(field)
        textField = field
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, property: String?) {
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
        field.property = property
    }

    override func layout() {
        super.layout()
        let height = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: 2, y: floor((bounds.height - height) / 2), width: max(0, bounds.width - 4), height: height)
    }
}

/// Source type: icon and name.
final class TrackTypeCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var source: TrackSource?

    init() {
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(icon)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { label.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor }
    }

    func configure(_ source: TrackSource) {
        guard source != self.source else { return }
        self.source = source
        let (symbol, color): (String, NSColor) = {
            switch source {
            case .local: return ("music.note", .systemBlue)
            case .youtube: return ("play.rectangle", .systemRed)
            case .url: return ("link", .systemGreen)
            }
        }()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = color
        label.stringValue = source.rawValue.capitalized
        needsLayout = true
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 4, y: floor((bounds.height - 16) / 2), width: 16, height: 16)
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 26, y: floor((bounds.height - height) / 2), width: max(0, bounds.width - 28), height: height)
    }
}

/// Title cell: group chevron or member connector, editable title with group badges, and the
/// artist on a second line.
final class TrackTitleCellView: NSTableCellView {
    private enum Kind: Equatable { case individual, container(expanded: Bool), member(isMain: Bool) }

    private let chevron = NSButton()
    private let connector = TrackGroupConnectorView()
    private let groupIcon = NSImageView()
    private let title = TrackEditableTextField(labelWithString: "")
    private let badge = TrackBadgeView()
    private let artist = NSTextField(labelWithString: "")
    private var kind: Kind = .individual
    private var groupId: String?
    private var onToggle: ((String) -> Void)?

    private static let titleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    private static let containerFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
    private static let memberFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private static let artistFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    init(delegate: NSTextFieldDelegate) {
        super.init(frame: .zero)
        chevron.isBordered = false
        chevron.bezelStyle = .regularSquare
        chevron.imagePosition = .imageOnly
        chevron.contentTintColor = .controlAccentColor
        chevron.wantsLayer = true
        chevron.layer?.cornerRadius = 9
        chevron.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.1).cgColor
        chevron.target = self
        chevron.action = #selector(toggleGroup)
        groupIcon.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
        groupIcon.contentTintColor = .controlAccentColor
        groupIcon.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        title.isEditable = true
        title.delegate = delegate
        title.focusRingType = .none
        title.property = "title"
        for field in [title, artist] {
            field.lineBreakMode = .byTruncatingTail
            field.cell?.truncatesLastVisibleLine = true
            field.cell?.usesSingleLineMode = true
        }
        artist.font = Self.artistFont
        artist.textColor = .secondaryLabelColor
        for view in [chevron, connector, groupIcon, title, badge, artist] as [NSView] { addSubview(view) }
        textField = title
        applyKind()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: TrackDisplayItem, title text: String, isMainTrack: Bool, onToggle: @escaping (String) -> Void) {
        self.onToggle = onToggle
        let track = item.track
        let newKind: Kind
        switch item {
        case .individual: newKind = .individual; groupId = nil
        case .container(let grouped): newKind = .container(expanded: grouped.isExpanded); groupId = grouped.group.id
        case .groupMember(_, let id): newKind = .member(isMain: isMainTrack); groupId = id
        }
        if title.currentEditor() == nil, title.stringValue != text { title.stringValue = text }
        let showsArtist = !track.artist.isEmpty && track.artist != "Unknown"
        artist.isHidden = !showsArtist
        if showsArtist, artist.stringValue != track.artist { artist.stringValue = track.artist }
        if case .container(let grouped) = item {
            badge.configure(.count(grouped.trackCount))
            chevron.toolTip = "Click to \(grouped.isExpanded ? "collapse" : "expand") group (\(grouped.trackCount) tracks)"
        } else if isMainTrack {
            badge.configure(.main)
        }
        if newKind != kind {
            kind = newKind
            applyKind()
        }
        needsLayout = true
    }

    private func applyKind() {
        chevron.isHidden = true
        connector.isHidden = true
        groupIcon.isHidden = true
        badge.isHidden = true
        badge.toolTip = nil
        switch kind {
        case .individual:
            title.font = Self.titleFont
            title.textColor = .labelColor
        case .container(let expanded):
            chevron.isHidden = false
            groupIcon.isHidden = false
            badge.isHidden = false
            chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            title.font = Self.containerFont
            title.textColor = .controlAccentColor
        case .member(let isMain):
            connector.isHidden = false
            connector.isMain = isMain
            badge.isHidden = !isMain
            if isMain { badge.toolTip = "Main track in group" }
            title.font = Self.memberFont
            title.textColor = .labelColor
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            // Readable on the selection highlight.
            let emphasized = backgroundStyle == .emphasized
            artist.textColor = emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            if case .container = kind { title.textColor = emphasized ? .alternateSelectedControlTextColor : .controlAccentColor }
        }
    }

    @objc private func toggleGroup() {
        if let groupId { onToggle?(groupId) }
    }

    override func layout() {
        super.layout()
        let b = bounds
        var x: CGFloat = 4
        switch kind {
        case .individual:
            break
        case .container:
            chevron.frame = NSRect(x: x, y: floor((b.height - 18) / 2), width: 18, height: 18)
            x += 18 + 8
            groupIcon.frame = NSRect(x: x, y: 0, width: 14, height: 14)
        case .member:
            connector.frame = NSRect(x: x, y: 0, width: 24, height: b.height)
            x += 24 + 8
        }
        let titleHeight = ceil(title.intrinsicContentSize.height)
        let artistHeight = artist.isHidden ? 0 : ceil(artist.intrinsicContentSize.height)
        let total = titleHeight + (artist.isHidden ? 0 : artistHeight + 1)
        let top = floor((b.height + total) / 2) // flipped = false: y grows upwards
        let titleY = top - titleHeight
        var titleX = x
        if case .container = kind {
            groupIcon.frame.origin.y = titleY + floor((titleHeight - 14) / 2)
            titleX += 18
        }
        let badgeWidth = badge.isHidden ? 0 : badge.intrinsicContentSize.width
        // An editable field has no intrinsic width: measure its text.
        let textWidth = ceil(title.cell?.cellSize.width ?? 0) + 2
        let titleWidth = min(textWidth, max(0, b.width - titleX - 4 - (badgeWidth > 0 ? badgeWidth + 4 : 0)))
        title.frame = NSRect(x: titleX, y: titleY, width: max(0, titleWidth), height: titleHeight)
        if !badge.isHidden {
            badge.frame = NSRect(x: title.frame.maxX + 4, y: titleY + floor((titleHeight - 16) / 2), width: badgeWidth, height: 16)
        }
        if !artist.isHidden {
            artist.frame = NSRect(x: titleX, y: titleY - 1 - artistHeight, width: max(0, b.width - titleX - 4), height: artistHeight)
        }
    }
}

/// Connector from a group member to its container (vertical and horizontal line, then a dot;
/// the main track's dot is yellow).
final class TrackGroupConnectorView: NSView {
    var isMain = false { didSet { if isMain != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        let line = NSColor.secondaryLabelColor.withAlphaComponent(0.4)
        line.setFill()
        let midY = floor(bounds.midY)
        NSRect(x: 8, y: midY - 10, width: 1, height: 20).fill()
        NSRect(x: 9, y: midY, width: 8, height: 1).fill()
        (isMain ? NSColor.systemYellow : NSColor.secondaryLabelColor.withAlphaComponent(0.6)).setFill()
        NSBezierPath(ovalIn: NSRect(x: 17, y: midY - 1.5, width: 4, height: 4)).fill()
    }
}

/// Track count of a group, or the MAIN mark of a group's main track.
final class TrackBadgeView: NSView {
    enum Content: Equatable { case count(Int), main }
    private var content: Content = .main
    private var text = NSAttributedString()

    func configure(_ content: Content) {
        guard content != self.content || text.length == 0 else { return }
        self.content = content
        switch content {
        case .count(let n):
            text = NSAttributedString(string: "♫ \(n)", attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
                .foregroundColor: NSColor.controlAccentColor,
            ])
        case .main:
            text = NSAttributedString(string: "★ MAIN", attributes: [
                .font: NSFont.systemFont(ofSize: 8, weight: .bold),
                .foregroundColor: NSColor.systemYellow,
            ])
        }
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(text.size().width) + 12, height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let accent: NSColor = content == .main ? .systemYellow : .controlAccentColor
        let path = NSBezierPath(roundedRect: rect, xRadius: content == .main ? 3 : 8, yRadius: content == .main ? 3 : 8)
        accent.withAlphaComponent(content == .main ? 0.2 : 0.15).setFill()
        path.fill()
        if content != .main {
            accent.withAlphaComponent(0.3).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
        let size = text.size()
        text.draw(at: NSPoint(x: floor((bounds.width - size.width) / 2), y: floor((bounds.height - size.height) / 2)))
    }
}

// MARK: - Hosted SwiftUI cells

/// Waveform cell (play button, waveform, seek). A reused cell gets the new track's slot and
/// playback state through its new root view.
struct TrackWaveformCellRoot: View {
    let track: Track
    let audioService: AudioService
    let waveformServiceHolder: WaveformServiceHolder
    let collectionService: CollectionService

    var body: some View {
        WaveformColumn.make(track: track, audioService: audioService,
                            waveformServiceHolder: waveformServiceHolder, collectionService: collectionService)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TrackRatingCellRoot: View {
    let trackId: Int
    let rating: Int
    let metadataManager: TrackMetadataManager

    var body: some View {
        InteractiveStarRating_New(trackId: trackId, rating: rating, metadataManager: metadataManager)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct TrackTagsCellRoot: View {
    let trackId: Int
    let tags: [String]
    let metadataManager: TrackMetadataManager
    @Binding var isTextFieldFocused: Bool

    var body: some View {
        InteractiveTagsView_New(trackId: trackId, tags: tags, metadataManager: metadataManager,
                                isTextFieldFocused: $isTextFieldFocused)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

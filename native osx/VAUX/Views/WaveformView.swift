import SwiftUI
import Combine

// MARK: - Waveform Service Holder

final class WaveformStatusModel: ObservableObject {
    @Published var missingCount = 0
    @Published var analyzingCount = 0
}

/// Whether a track marked "no waveform" (`.empty`) still has its file, as last checked off
/// the main thread. Cells read this instead of probing the filesystem while drawing.
enum WaveformFileStatus {
    case present
    case missing
}

/// One track's decoded waveform, observed by that track's waveform cell.
final class TrackWaveformSlot: ObservableObject {
    let trackId: Int
    @Published fileprivate(set) var data: [Double]?
    /// `nil` until `WaveformDataStore.requestFileStatus` has checked the file.
    @Published fileprivate(set) var fileStatus: WaveformFileStatus?
    fileprivate var isLoadPending = false
    fileprivate var didLoad = false
    /// A cell has asked for this slot (prefetched slots have not, until their row appears).
    fileprivate var wasShown = false
    fileprivate var lastUse: UInt64 = 0

    init(trackId: Int) {
        self.trackId = trackId
    }
}

/// Decoded waveforms for the rows on screen plus a small look-ahead, under a fixed budget.
///
/// - A slot lives while a cell holds it (the store keeps it weakly), plus in a bounded
///   most-recently-used set (`retainedSlotLimit`). Everything else is dropped and reloaded
///   from the database (`loadWaveformBins`) when its row comes back.
/// - Rows that appear queue a load; their neighbours in the current row order
///   (`setRowOrder`) are prefetched after them.
/// - Results are tied to `CollectionService.collectionGeneration`: when the collection changes,
///   every slot is cleared and in-flight loads or analysis results for the old one are ignored.
final class WaveformDataStore {
    /// Slots kept after their row leaves the screen, most recently used first. 256 samples
    /// (2 KiB) each, so about 1 MiB at most, whatever the library size.
    static let retainedSlotLimit = 500
    /// Neighbouring rows prefetched around a row that appears.
    static let prefetchBehind = 20
    static let prefetchAhead = 40
    private static let chunkSize = 80

    /// Live slots, held weakly: a cell's `@ObservedObject` keeps its own alive.
    private let liveSlots = NSMapTable<NSNumber, TrackWaveformSlot>(keyOptions: .strongMemory, valueOptions: .weakMemory)
    /// Strong references to recently used slots (the look-ahead and recently scrolled-past rows).
    private var retained: [Int: TrackWaveformSlot] = [:]
    private var useClock: UInt64 = 0

    /// Rows on screen waiting for their samples; served before prefetches.
    private var priorityIds: [Int] = []
    private var prefetchIds: [Int] = []
    /// Rows that appeared since the last flush; their neighbours get prefetched.
    private var prefetchCenters: [Int] = []
    private var flushTask: Task<Void, Never>?

    /// Current row order (track ids) of the visible table, for prefetching.
    private var rowOrder: [Int] = []
    private var rowPosition: [Int: Int] = [:]

    /// File checks for `.empty` tracks, by track id (with the path that was checked).
    private var fileStatusCache: [Int: (path: String, status: WaveformFileStatus)] = [:]
    private var fileChecksInFlight: Set<Int> = []
    private static let fileCheckQueue = DispatchQueue(label: "waveform.file-status", qos: .utility)

    private var generation = 0
    weak var collectionService: CollectionService? {
        didSet { syncGeneration() }
    }
    /// Loads samples for track ids. Defaults to the collection database.
    var loader: (([Int]) async -> [Int: [Double]])?

    /// Receives the track ids analysis should serve first (rows on screen, newest first, then
    /// the look-ahead around the newest), at most every `priorityPublishDelay`.
    var onAnalysisPriorityChange: (([Int]) -> Void)? {
        didSet { schedulePriorityPublish() }
    }
    /// Rows whose cells were built most recently, newest last.
    private var recentlyShownIds: [Int] = []
    private static let recentlyShownLimit = 64
    private static let priorityPublishDelay: TimeInterval = 0.1
    private var isPriorityPublishScheduled = false

    // MARK: Cells

    /// The waveform status a cell should show: the collection's live value, which analysis
    /// results update in place, so a row built before its waveform arrived still finds it.
    func currentStatus(of track: Track) -> WaveformStatus {
        guard let id = track.id, let live = collectionService?.track(id: id) else { return track.waveformStatus }
        return live.waveformStatus
    }

    /// The slot for a row's waveform cell. Queues a load when the row has a stored waveform
    /// that is not in memory.
    func slot(for id: Int, loadIfNeeded: Bool = true) -> TrackWaveformSlot {
        syncGeneration()
        let slot: TrackWaveformSlot
        if let existing = liveSlots.object(forKey: NSNumber(value: id)) {
            slot = existing
        } else {
            slot = TrackWaveformSlot(trackId: id)
            liveSlots.setObject(slot, forKey: NSNumber(value: id))
            if let cached = fileStatusCache[id] {
                slot.fileStatus = cached.status
            }
        }
        if !slot.wasShown {
            // First time on screen (new, or prefetched earlier): extend the look-ahead from here.
            slot.wasShown = true
            prefetchCenters.append(id)
            scheduleFlush()
        }
        touch(slot)
        noteShown(id)
        if loadIfNeeded, id >= 0, slot.data == nil, !slot.didLoad, !slot.isLoadPending {
            slot.isLoadPending = true
            priorityIds.append(id)
            scheduleFlush()
        }
        return slot
    }

    /// Checks off the main thread whether an `.empty` track's file exists; the answer lands in
    /// the slot (and a small cache) so drawing never touches the filesystem.
    func requestFileStatus(for slot: TrackWaveformSlot, path: String) {
        guard slot.fileStatus == nil else { return }
        let id = slot.trackId
        if let cached = fileStatusCache[id], cached.path == path {
            slot.fileStatus = cached.status
            return
        }
        guard path.hasPrefix("/") else {
            // Relative paths are resolved by the analyser; treat them as present (as before).
            slot.fileStatus = .present
            return
        }
        guard fileChecksInFlight.insert(id).inserted else { return }
        let generation = self.generation
        Self.fileCheckQueue.async { [weak self] in
            let status: WaveformFileStatus = FileManager.default.fileExists(atPath: path) ? .present : .missing
            DispatchQueue.main.async {
                guard let self else { return }
                self.fileChecksInFlight.remove(id)
                guard generation == self.generation else { return }
                self.fileStatusCache[id] = (path, status)
                self.liveSlots.object(forKey: NSNumber(value: id))?.fileStatus = status
            }
        }
    }

    /// Row order of the table on screen, used to prefetch neighbours of rows that appear.
    func setRowOrder(_ ids: [Int]) {
        guard ids != rowOrder else { return }
        rowOrder = ids
        var positions: [Int: Int] = [:]
        positions.reserveCapacity(ids.count)
        for (position, id) in ids.enumerated() {
            positions[id] = position
        }
        rowPosition = positions
        schedulePriorityPublish()
    }

    // MARK: Analysis priority

    private func noteShown(_ id: Int) {
        guard id >= 0 else { return }
        if recentlyShownIds.last == id { return }
        if let index = recentlyShownIds.lastIndex(of: id) {
            recentlyShownIds.remove(at: index)
        }
        recentlyShownIds.append(id)
        if recentlyShownIds.count > Self.recentlyShownLimit {
            recentlyShownIds.removeFirst(recentlyShownIds.count - Self.recentlyShownLimit)
        }
        schedulePriorityPublish()
    }

    /// Coalesces scrolling into a few priority updates per second.
    private func schedulePriorityPublish() {
        guard onAnalysisPriorityChange != nil, !isPriorityPublishScheduled else { return }
        isPriorityPublishScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.priorityPublishDelay) { [weak self] in
            guard let self else { return }
            self.isPriorityPublishScheduled = false
            self.onAnalysisPriorityChange?(self.analysisPriority())
        }
    }

    /// Rows on screen (newest first), then the same look-ahead as waveform loading
    /// (`prefetchAhead` rows after the newest row in table order, then `prefetchBehind` before).
    private func analysisPriority() -> [Int] {
        var ids: [Int] = []
        var seen = Set<Int>()
        for id in recentlyShownIds.reversed() where seen.insert(id).inserted {
            ids.append(id)
        }
        if let newest = recentlyShownIds.last, let position = rowPosition[newest], !rowOrder.isEmpty {
            let ahead = rowOrder[(position + 1)..<min(rowOrder.count, position + 1 + Self.prefetchAhead)]
            let behind = rowOrder[max(0, position - Self.prefetchBehind)..<position].reversed()
            for id in ahead where id >= 0 && seen.insert(id).inserted { ids.append(id) }
            for id in behind where id >= 0 && seen.insert(id).inserted { ids.append(id) }
        }
        return ids
    }

    // MARK: Results

    /// A finished analysis. Only a slot that is in memory (its row on screen or recently
    /// used) is updated; others are read from the database when their row appears.
    func apply(trackId: Int, data: [Double]?, generation: Int) {
        syncGeneration()
        guard generation == self.generation,
              let slot = liveSlots.object(forKey: NSNumber(value: trackId)) else { return }
        slot.isLoadPending = false
        slot.didLoad = true
        slot.data = data
        if data?.isEmpty == false {
            slot.fileStatus = nil
            fileStatusCache.removeValue(forKey: trackId)
        }
    }

    func invalidate(trackId: Int) {
        fileStatusCache.removeValue(forKey: trackId)
        guard let slot = liveSlots.object(forKey: NSNumber(value: trackId)) else { return }
        slot.data = nil
        slot.fileStatus = nil
        slot.didLoad = false
        slot.isLoadPending = false
    }

    func invalidateAll() {
        flushTask?.cancel()
        flushTask = nil
        priorityIds.removeAll()
        prefetchIds.removeAll()
        prefetchCenters.removeAll()
        retained.removeAll()
        fileStatusCache.removeAll()
        if let slots = liveSlots.objectEnumerator() {
            for case let slot as TrackWaveformSlot in slots {
                slot.data = nil
                slot.fileStatus = nil
                slot.didLoad = false
                slot.isLoadPending = false
            }
        }
    }

    // MARK: Internals

    /// Forgets everything once the open collection changes: track ids of the old one mean
    /// nothing in the new one. Can run while a cell is being built, so it publishes nothing
    /// now: old slots are simply never handed out again, and are cleared on the next turn.
    private func syncGeneration() {
        let current = collectionService?.collectionGeneration ?? generation
        guard current != generation else { return }
        generation = current
        var stale: [TrackWaveformSlot] = []
        if let slots = liveSlots.objectEnumerator() {
            for case let slot as TrackWaveformSlot in slots {
                stale.append(slot)
            }
        }
        flushTask?.cancel()
        flushTask = nil
        liveSlots.removeAllObjects()
        retained.removeAll()
        priorityIds.removeAll()
        prefetchIds.removeAll()
        prefetchCenters.removeAll()
        fileStatusCache.removeAll()
        rowOrder = []
        rowPosition = [:]
        recentlyShownIds.removeAll()
        if !stale.isEmpty {
            DispatchQueue.main.async {
                for slot in stale {
                    slot.data = nil
                    slot.fileStatus = nil
                }
            }
        }
    }

    private func touch(_ slot: TrackWaveformSlot) {
        useClock &+= 1
        slot.lastUse = useClock
        retained[slot.trackId] = slot
        if retained.count > Self.retainedSlotLimit + Self.retainedSlotLimit / 4 {
            trimRetained()
        }
    }

    /// Drops the least recently used slots beyond the budget. A slot a cell still shows
    /// stays alive through that cell.
    private func trimRetained() {
        let excess = retained.count - Self.retainedSlotLimit
        guard excess > 0 else { return }
        let oldest = retained.values.sorted { $0.lastUse < $1.lastUse }.prefix(excess)
        for slot in oldest {
            retained.removeValue(forKey: slot.trackId)
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard !Task.isCancelled else { return }
            await self.flush()
            // A cancelled flush must not clear the task that replaced it.
            guard !Task.isCancelled else { return }
            self.flushTask = nil
            if !self.priorityIds.isEmpty || !self.prefetchIds.isEmpty || !self.prefetchCenters.isEmpty {
                self.scheduleFlush()
            }
        }
    }

    /// Queues the neighbours of rows that appeared, if their waveform is stored but not in memory.
    private func expandPrefetchCenters() {
        guard !prefetchCenters.isEmpty else { return }
        let centers = prefetchCenters
        prefetchCenters.removeAll()
        guard !rowOrder.isEmpty else { return }
        var seen = Set<Int>()
        for center in centers {
            guard let position = rowPosition[center] else { continue }
            let lower = max(0, position - Self.prefetchBehind)
            let upper = min(rowOrder.count - 1, position + Self.prefetchAhead)
            guard lower <= upper else { continue }
            for neighbour in rowOrder[lower...upper] where neighbour >= 0 && seen.insert(neighbour).inserted {
                if let slot = liveSlots.object(forKey: NSNumber(value: neighbour)) {
                    touch(slot)
                    continue
                }
                if let collectionService, collectionService.track(id: neighbour)?.waveformStatus != .ready {
                    continue
                }
                let slot = TrackWaveformSlot(trackId: neighbour)
                slot.isLoadPending = true
                liveSlots.setObject(slot, forKey: NSNumber(value: neighbour))
                touch(slot)
                prefetchIds.append(neighbour)
            }
        }
    }

    @MainActor
    private func flush() async {
        while !Task.isCancelled {
            expandPrefetchCenters()
            // Rows on screen first, then the look-ahead.
            let batch: [Int]
            if !priorityIds.isEmpty {
                batch = Array(priorityIds.prefix(Self.chunkSize))
                priorityIds.removeFirst(batch.count)
            } else if !prefetchIds.isEmpty {
                batch = Array(prefetchIds.prefix(Self.chunkSize))
                prefetchIds.removeFirst(batch.count)
            } else {
                return
            }
            // Skip slots that were dropped (row gone, not retained) before their load started.
            let wanted = batch.filter { liveSlots.object(forKey: NSNumber(value: $0)) != nil }
            guard !wanted.isEmpty else { continue }
            let requestGeneration = generation
            let loaded: [Int: [Double]]
            if let loader {
                loaded = await loader(wanted)
            } else if let collectionService {
                loaded = await collectionService.loadWaveformBins(ids: wanted)
            } else {
                return
            }
            // `invalidateAll()` (waveforms cleared or regenerated) cancels this loop: drop what it loaded.
            guard !Task.isCancelled else { return }
            syncGeneration()
            guard requestGeneration == generation else { return }
            for id in wanted {
                guard let slot = liveSlots.object(forKey: NSNumber(value: id)) else { continue }
                slot.isLoadPending = false
                slot.didLoad = true
                if let bins = loaded[id] {
                    slot.data = bins
                }
            }
        }
    }
}

class WaveformServiceHolder: ObservableObject {
    @Published var service: WaveformProcessingService?
    let status = WaveformStatusModel()
    let waveformStore = WaveformDataStore()
    private var waveformCancellable: AnyCancellable?

    var analyzingCount: Int {
        status.analyzingCount
    }

    func ensure(collectionService: CollectionService) {
        waveformStore.collectionService = collectionService
        guard service == nil else { return }
        collectionService.waveformStatus = status
        service = WaveformProcessingService(collectionService: collectionService, status: status)
        collectionService.syncMissingWaveformCount()
        let service = self.service
        waveformStore.onAnalysisPriorityChange = { [weak service] ids in
            service?.setPriority(ids)
        }
        // The service queues every missing waveform itself when it subscribes to the tracks.
        waveformCancellable = collectionService.waveformDidUpdate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                self?.waveformStore.apply(trackId: update.trackId, data: update.bins, generation: update.generation)
            }
    }
}

struct WaveformAnalysisStatusBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("analysing")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
            Text("\(count)")
                .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundColor(.primary)
            Text(count == 1 ? "track" : "tracks")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Analysing tracks")
        .accessibilityValue("\(count) remaining")
    }
}

struct WaveformAnalysisOverlay: View {
    let collectionService: CollectionService
    let waveformServiceHolder: WaveformServiceHolder

    var body: some View {
        WaveformAnalysisOverlayBadge(status: waveformServiceHolder.status)
            .onAppear {
                waveformServiceHolder.ensure(collectionService: collectionService)
            }
    }
}

private struct WaveformAnalysisOverlayBadge: View {
    @ObservedObject var status: WaveformStatusModel

    var body: some View {
        let missingCount = status.missingCount
        VStack {
            Spacer()
            HStack {
                Spacer()
                if missingCount > 0 {
                    WaveformAnalysisStatusBadge(count: missingCount)
                        .padding(.trailing, 16)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: missingCount)
        .allowsHitTesting(false)
    }
}

struct WaveformView: View {
    /// When `true`, bar count follows view width (~one bar per two points). When `false`, a fixed compact bar count is used (list rows when not actively playing this track).
    var highDetail: Bool = true
    /// Fixed number of vertical bars used when `highDetail` is `false`.
    static let compactListBarCount: Int = 96

    let waveformData: [Double]
    let progress: Double // 0.0 - 1.0
    let markers: [TimeMarker]
    let durationMs: Int
    var isPlaying: Bool = false // Whether the sound is currently playing
    var activeColor: Color = AppStyle.mainColor
    var inactiveColor: Color = .gray.opacity(0.5)
    var progressLineColor: Color = AppStyle.mainColor
    var markerColor: Color = AppStyle.mainColor
    var lineWidth: CGFloat = 2.0
    var onTap: ((Double) -> Void)? = nil // Callback for tap events with position ratio

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                guard !waveformData.isEmpty else { return }

                let centerY = size.height / 2.0
                let maxAmplitude = size.height * 0.4

                let targetPoints = targetPointCount(forWidth: size.width)
                let data = downsample(waveformData, to: targetPoints)
                if data.isEmpty { return }

                let spacing = size.width / CGFloat(max(1, data.count - 1))
                let clampedProgress = max(0.0, min(1.0, progress))
                let splitIndex = Int((clampedProgress * Double(data.count)).rounded(.down))

                var playedPath = Path()
                var unplayedPath = Path()

                for i in 0..<data.count {
                    let x = CGFloat(i) * spacing
                    let amplitude = CGFloat(max(0.0, min(1.0, data[i]))) * maxAmplitude
                    let topY = centerY - amplitude
                    let bottomY = centerY + amplitude

                    if i < splitIndex {
                        playedPath.move(to: CGPoint(x: x, y: topY))
                        playedPath.addLine(to: CGPoint(x: x, y: bottomY))
                    } else {
                        unplayedPath.move(to: CGPoint(x: x, y: topY))
                        unplayedPath.addLine(to: CGPoint(x: x, y: bottomY))
                    }
                }

                context.stroke(playedPath, with: .color(activeColor), lineWidth: lineWidth)
                context.stroke(unplayedPath, with: .color(inactiveColor), lineWidth: lineWidth)

                // Draw markers (full-height bar + small label near the top, to the right of the bar)
                if durationMs > 0 {
                    let labelFont = Font.system(size: 11, weight: .regular)
                    let paddingH: CGFloat = 6
                    let paddingV: CGFloat = 3
                    let elementSpacing: CGFloat = 4
                    let labelTop: CGFloat = 2

                    for marker in markers {
                        let ratio = max(0.0, min(1.0, Double(marker.time) / Double(durationMs)))
                        let x = CGFloat(ratio) * size.width

                        // Marker bar
                        var bar = Path()
                        bar.move(to: CGPoint(x: x, y: 0))
                        bar.addLine(to: CGPoint(x: x, y: size.height))
                        let color = marker.color ?? markerColor
                        context.stroke(bar, with: .color(color), lineWidth: 2)

                        // Label background rect positioned to the right of the bar
                        let text = Text(marker.label)
                            .font(labelFont)
                        let resolved = context.resolve(text)
                        let textSize = resolved.measure(in: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
                        let bgWidth = min(100, textSize.width) + paddingH * 2
                        let bgHeight = textSize.height + paddingV * 2
                        let bgRect = CGRect(
                            x: min(max(0, x + elementSpacing), size.width - bgWidth),
                            y: labelTop,
                            width: bgWidth,
                            height: bgHeight
                        )

                        let rounded = RoundedRectangle(cornerRadius: 4).path(in: bgRect)
                        context.fill(rounded, with: .color(color.opacity(0.85)))

                        // Draw text centered vertically in bg rect
                        let textPoint = CGPoint(
                            x: bgRect.minX + paddingH,
                            y: bgRect.midY
                        )
                        context.draw(text, at: textPoint, anchor: .leading)
                    }
                }
            }
            .contentShape(Rectangle()) // Make the entire area tappable
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { gesture in
                        handleTap(at: gesture.location, in: geo.size)
                    }
            )
        }
    }

    private func handleTap(at location: CGPoint, in size: CGSize) {
        guard onTap != nil else { return }
        
        // Calculate the ratio based on x position
        // The waveform bars are distributed across the full width with spacing
        // The last bar is at (data.count - 1) * spacing, which might not reach the very right edge
        // So we should normalize the tap position relative to the actual waveform bounds
        guard !waveformData.isEmpty else { 
            print("[WaveformView] handleTap: waveformData is empty")
            return 
        }
        
        let targetPoints = targetPointCount(forWidth: size.width)
        let data = downsample(waveformData, to: targetPoints)
        if data.isEmpty { 
            print("[WaveformView] handleTap: downsampled data is empty")
            return 
        }
        
        let spacing = size.width / CGFloat(max(1, data.count - 1))
        let actualWaveformWidth = CGFloat(data.count - 1) * spacing
        
        // Calculate ratio based on the actual waveform width, not the full view width
        let ratio = max(0.0, min(1.0, location.x / actualWaveformWidth))
        
        // Concise logging for debugging tap issues (NEW VERSION)
        print("🎯 [WaveformView] TAP: x=\(Int(location.x))/\(Int(size.width)) → ratio=\(String(format: "%.3f", ratio)) (\(Int(ratio * 100))%)")
        print("  📊 Data: \(waveformData.count)→\(data.count) points, spacing=\(String(format: "%.1f", spacing)), width=\(String(format: "%.1f", actualWaveformWidth))")
        
        onTap?(ratio)
    }

    private func targetPointCount(forWidth width: CGFloat) -> Int {
        if highDetail {
            return max(1, Int(width / 2.0))
        }
        return Self.compactListBarCount
    }

    private func downsample(_ source: [Double], to targetPoints: Int) -> [Double] {
        guard !source.isEmpty else { return [0.0] }
        guard targetPoints > 0 else { return [0.0] }
        if source.count <= targetPoints { return source }

        var result = Array(repeating: 0.0, count: targetPoints)
        let ratio = Double(source.count) / Double(targetPoints)
        
        for i in 0..<targetPoints {
            let start = Int(Double(i) * ratio)
            let end = min(Int(Double(i + 1) * ratio), source.count)
            if start >= end {
                result[i] = abs(source[min(start, source.count - 1)])
                continue
            }
            var maxValue = 0.0
            var j = start
            while j < end { // tight loop
                let v = abs(source[j])
                if v > maxValue { maxValue = v }
                j += 1
            }
            result[i] = maxValue
        }
        
        return result
    }
}

// MARK: - Table Column Component

/// Play/pause + waveform for a track row. `Equatable` so SwiftUI skips redundant redraws when only other rows' playback state changes.
private struct WaveformListCell: View, Equatable {
    let track: Track
    let waveformData: [Double]
    let playbackProgress: Double
    let isPlayingThisTrack: Bool
    let highDetailWaveform: Bool
    let audioService: AudioService

    static func == (lhs: WaveformListCell, rhs: WaveformListCell) -> Bool {
        guard lhs.track.id == rhs.track.id else { return false }
        guard lhs.waveformData.count == rhs.waveformData.count else { return false }
        guard lhs.track.timeMarkers.count == rhs.track.timeMarkers.count else { return false }
        guard lhs.isPlayingThisTrack == rhs.isPlayingThisTrack else { return false }
        guard lhs.highDetailWaveform == rhs.highDetailWaveform else { return false }
        return abs(lhs.playbackProgress - rhs.playbackProgress) < 0.0001
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: {
                handlePlayPauseButtonTap(track: track)
            }) {
                Image(systemName: isPlayingThisTrack ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
                    .foregroundColor(AppStyle.mainColor)
            }
            .buttonStyle(PlainButtonStyle())
            .help(isPlayingThisTrack ? "Pause track" : "Play track")

            WaveformView(
                highDetail: highDetailWaveform,
                waveformData: waveformData,
                progress: playbackProgress,
                markers: track.timeMarkers,
                durationMs: track.duration,
                isPlaying: isPlayingThisTrack,
                onTap: { ratio in
                    handleWaveformTap(track: track, ratio: ratio)
                }
            )
            .frame(height: 36)
        }
    }

    private func handlePlayPauseButtonTap(track: Track) {
        if audioService.currentTrack?.id == track.id {
            if audioService.isPlaying {
                audioService.pause()
            } else {
                audioService.play()
            }
        } else {
            Task {
                _ = await audioService.loadTrack(track)
                audioService.play()
            }
        }
    }

    private func handleWaveformTap(track: Track, ratio: Double) {
        print("🎵 [WaveformColumn] SEEK: Track \(track.id ?? -1) '\(track.title)'")
        print("  ⏱️ Stored: \(track.duration)ms (\(track.duration/1000)s) | Current Audio: \(String(format: "%.1f", audioService.duration))s | Ratio: \(String(format: "%.3f", ratio))")

        if audioService.currentTrack?.id == track.id {
            let seekTimeSeconds = audioService.duration * ratio
            print("  🎯 Current track seek: \(String(format: "%.1f", seekTimeSeconds))s")
            audioService.play()
            audioService.seek(to: seekTimeSeconds)
        } else {
            Task {
                let player = await audioService.loadTrack(track)
                audioService.play()

                if let player = player {
                    player.currentTime = 0.0
                    let correctDuration = player.duration

                    let seekTimeSeconds = correctDuration * ratio
                    print("  🎯 New track seek: \(String(format: "%.1f", seekTimeSeconds))s (correct duration: \(String(format: "%.1f", correctDuration))s)")
                    audioService.seek(to: seekTimeSeconds)

                    let correctDuration2 = player.duration
                    if abs(correctDuration2 - correctDuration) > 1.0 {
                        let seekTimeSeconds = correctDuration2 * ratio
                        print("  🎯 New track seek: \(String(format: "%.1f", seekTimeSeconds))s (correct duration: \(String(format: "%.1f", correctDuration))s)")
                        audioService.seek(to: seekTimeSeconds)
                    }
                } else {
                    print("  ❌ Failed to load track")
                }
            }
        }
    }
}

struct WaveformColumn: View {
    let track: Track
    /// Live status (see `WaveformDataStore.currentStatus(of:)`), not the row's snapshot.
    let waveformStatus: WaveformStatus
    let audioService: AudioService
    let waveformServiceHolder: WaveformServiceHolder
    let collectionService: CollectionService
    @ObservedObject var slot: TrackWaveformSlot
    /// This row's own playback state: changes only while this track is the current one, so a
    /// playback tick re-renders the playing row's cell and no other.
    @ObservedObject var playback: TrackPlaybackState

    /// The cell for a table row. Tables call this from their column builders; nothing here
    /// observes `AudioService` or the playback clock.
    static func make(
        track: Track,
        audioService: AudioService,
        waveformServiceHolder: WaveformServiceHolder,
        collectionService: CollectionService
    ) -> WaveformColumn {
        let store = waveformServiceHolder.waveformStore
        let id = track.id ?? -1
        let status = store.currentStatus(of: track)
        return WaveformColumn(
            track: track,
            waveformStatus: status,
            audioService: audioService,
            waveformServiceHolder: waveformServiceHolder,
            collectionService: collectionService,
            slot: store.slot(for: id, loadIfNeeded: status == .ready),
            playback: audioService.playbackState(for: id)
        )
    }

    var body: some View {
        columnBodyContent()
    }

    @ViewBuilder
    private func columnBodyContent() -> some View {
        if let data = slot.data, !data.isEmpty {
            WaveformListCell(
                track: track,
                waveformData: data,
                playbackProgress: playback.progress,
                isPlayingThisTrack: playback.isPlaying,
                highDetailWaveform: playback.isPlaying,
                audioService: audioService
            )
            .equatable()
        } else if waveformStatus == .empty || slot.data?.isEmpty == true {
            // No waveform because the analyser could not read the file. Whether the file is
            // back is checked off the main thread (cached in the slot), never while drawing.
            switch slot.fileStatus {
            case .present:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Analyzing…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .onAppear {
                    waveformServiceHolder.ensure(collectionService: collectionService)
                    waveformServiceHolder.service?.analyzeIfMissing(track)
                }
            case .missing:
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                    Text("File missing")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            case nil:
                Color.clear
                    .onAppear {
                        waveformServiceHolder.waveformStore.requestFileStatus(for: slot, path: track.path)
                    }
            }
        } else if waveformStatus == .ready {
            // The waveform exists (status `.ready`) but the slot is still being
            // populated from the database after the row appeared. Render a
            // quiet placeholder instead of an "Analyzing…" spinner so fast
            // scrolling does not flash the label on every newly visible row.
            Color.clear
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Analyzing…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}

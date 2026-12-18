import Foundation
import AVFoundation
import Accelerate
import Combine

/// Background waveform analysis for the open collection.
///
/// - One queue per collection: every job carries the `collectionGeneration` it was queued for.
///   Opening or closing a collection cancels pending and running work (a running decode stops
///   at its next buffer) instead of only dropping its result.
/// - Bounded: at most `maxConcurrentAnalyses` decodes at `.utility` QoS, off the main thread and
///   off the SQLite queue (only the batched writes touch it).
/// - Visible first: `setPriority` (fed by `WaveformDataStore` with the rows on screen and the
///   look-ahead) is served before the rest of the queue, and re-read each time a worker is free.
/// - Results are stored in batches (one transaction, one prepared statement) and applied to the
///   UI in one main-thread hop per batch, a few times per second.
class WaveformProcessingService: ObservableObject {
    /// Two decodes keep a large first-time analysis moving without competing with the UI.
    static let maxConcurrentAnalyses = ProcessInfo.processInfo.activeProcessorCount >= 4 ? 2 : 1
    /// A batch is written when it reaches this size, or after `writeFlushDelay`.
    private static let writeBatchLimit = 32
    private static let writeFlushDelay: TimeInterval = 0.25
    /// Results for rows on screen are written sooner, so the cell fills in quickly.
    private static let priorityFlushDelay: TimeInterval = 0.05
    private static let statusPublishInterval: TimeInterval = 0.25
    /// Priority ids kept (rows on screen plus look-ahead).
    private static let priorityLimit = 200

    private let collectionService: CollectionService
    private let status: WaveformStatusModel
    private let workQueue = DispatchQueue(label: "waveform.analysis", qos: .utility, attributes: .concurrent)
    private let timerQueue = DispatchQueue(label: "waveform.analysis.timers", qos: .utility)

    // State below is guarded by `lock`.
    private let lock = NSLock()
    /// Generation the queued work belongs to.
    private var generation: Int
    /// Queued tracks by id; `pendingOrder` keeps their arrival order (entries already taken
    /// are skipped lazily).
    private var pending: [Int: Track] = [:]
    private var pendingOrder: [Int] = []
    private var pendingHead = 0
    private var priorityIds: [Int] = []
    private var prioritySet = Set<Int>()
    private var running: [Int: AnalysisJob] = [:]
    /// Workers busy, including cancelled jobs that have not returned yet: the bound holds.
    private var activeWorkers = 0
    private var writeBuffer: [(trackId: Int, bins: [Double])] = []
    private var flushDeadline: DispatchTime?
    private var statusPublishScheduled = false
    private var isShuttingDown = false

    private var tracksCancellable: AnyCancellable?
    private var generationCancellable: AnyCancellable?

    init(collectionService: CollectionService, status: WaveformStatusModel) {
        self.collectionService = collectionService
        self.status = status
        self.generation = collectionService.collectionGeneration
        // Sent synchronously when a collection opens or closes, so stale work stops at once.
        generationCancellable = collectionService.collectionGenerationDidChange
            .sink { [weak self] generation in
                self?.reset(to: generation)
            }
        tracksCancellable = collectionService.tracksPublisher
            .sink { [weak self] tracks in
                guard let self else { return }
                let generation = self.collectionService.collectionGeneration
                // Scanning the library for missing waveforms happens off the main thread.
                self.timerQueue.async {
                    self.enqueue(tracks: tracks.filter { $0.needsWaveformAnalysis && $0.id != nil }, generation: generation)
                }
            }
    }

    /// Queue a specific track (refresh, regenerate, corrupted empty waveform).
    func analyzeIfMissing(_ track: Track) {
        guard track.id != nil, track.waveformStatus != .ready, !track.isUrl else { return }
        enqueue(tracks: [track], generation: collectionService.collectionGeneration)
    }

    /// Queue every local track with no waveform. Independent of table visibility.
    func enqueueAllMissing() {
        let missing = collectionService.tracks.filter { $0.needsWaveformAnalysis && $0.id != nil }
        enqueue(tracks: missing, generation: collectionService.collectionGeneration)
    }

    /// Track ids to analyse first, most urgent first: the rows on screen, then the look-ahead.
    /// Replaces the previous list; work already running is not interrupted.
    func setPriority(_ ids: [Int]) {
        let capped = Array(ids.prefix(Self.priorityLimit))
        lock.lock()
        priorityIds = capped
        prioritySet = Set(capped)
        lock.unlock()
    }

    func shutdown() {
        lock.lock()
        isShuttingDown = true
        cancelAllLocked()
        lock.unlock()
        scheduleStatusPublish()
    }

    func clearAllWaveformData() {
        print("[Waveform] Clearing all waveform data to regenerate with time-based mapping")
        Task {
            do {
                try await collectionService.clearAllWaveformData()
                print("[Waveform] ✅ All waveform data cleared")
            } catch {
                print("[Waveform] ❌ Failed to clear waveform data: \(error)")
            }
        }
    }

    // MARK: Queue

    private func enqueue(tracks: [Track], generation: Int) {
        guard !tracks.isEmpty else { return }
        lock.lock()
        // Work read from a collection that is no longer open is never queued.
        guard !isShuttingDown, generation == collectionService.collectionGeneration else {
            lock.unlock()
            return
        }
        if generation != self.generation {
            self.generation = generation
            cancelAllLocked()
        }
        for track in tracks {
            guard let id = track.id, running[id] == nil else { continue }
            if pending.updateValue(track, forKey: id) == nil {
                pendingOrder.append(id)
            }
        }
        pumpLocked()
        lock.unlock()
        scheduleStatusPublish()
    }

    /// The open collection changed: drop everything queued for the previous one and cancel
    /// running decodes. Called from whichever queue opened or closed the collection.
    private func reset(to generation: Int) {
        lock.lock()
        if generation != self.generation {
            self.generation = generation
            cancelAllLocked()
        }
        lock.unlock()
        scheduleStatusPublish()
    }

    private func cancelAllLocked() {
        for job in running.values {
            job.cancel()
        }
        running.removeAll()
        pending.removeAll()
        pendingOrder.removeAll()
        pendingHead = 0
        priorityIds.removeAll()
        prioritySet.removeAll()
        writeBuffer.removeAll()
    }

    /// Next track to analyse: the most urgent visible one, else the oldest queued.
    private func takeNextLocked() -> Track? {
        for id in priorityIds {
            if let track = pending.removeValue(forKey: id) {
                return track
            }
        }
        while pendingHead < pendingOrder.count {
            let id = pendingOrder[pendingHead]
            pendingHead += 1
            if let track = pending.removeValue(forKey: id) {
                compactPendingOrderIfNeededLocked()
                return track
            }
        }
        pendingOrder.removeAll(keepingCapacity: true)
        pendingHead = 0
        return nil
    }

    private func compactPendingOrderIfNeededLocked() {
        guard pendingHead > 4_096, pendingHead * 2 > pendingOrder.count else { return }
        pendingOrder.removeFirst(pendingHead)
        pendingHead = 0
    }

    private func pumpLocked() {
        while !isShuttingDown, activeWorkers < Self.maxConcurrentAnalyses, let track = takeNextLocked() {
            guard let id = track.id else { continue }
            let job = AnalysisJob(trackId: id, generation: generation)
            running[id] = job
            activeWorkers += 1
            workQueue.async { [weak self] in
                self?.run(job, track: track)
            }
        }
    }

    // MARK: Work

    private func run(_ job: AnalysisJob, track: Track) {
        let bins = analyze(track, job: job)
        lock.lock()
        activeWorkers -= 1
        if running[job.trackId] === job {
            running.removeValue(forKey: job.trackId)
        }
        let isCurrent = !job.isCancelled && job.generation == generation && !isShuttingDown
        if isCurrent, let bins {
            writeBuffer.append((job.trackId, bins))
            if writeBuffer.count >= Self.writeBatchLimit {
                flushWritesLocked()
            } else {
                scheduleFlushLocked(after: prioritySet.contains(job.trackId) ? Self.priorityFlushDelay : Self.writeFlushDelay)
            }
        }
        pumpLocked()
        lock.unlock()
        scheduleStatusPublish()
    }

    /// Samples for a track, `[]` when its file is missing (stored, so it is not retried on every
    /// launch), or `nil` when nothing should be stored (cancelled, or the decode failed).
    private func analyze(_ track: Track, job: AnalysisJob) -> [Double]? {
        guard !job.isCancelled else { return nil }
        let trackId = job.trackId
        let resolvedPath = collectionService.resolveTrackPathForWaveform(track)
        guard !job.isCancelled else { return nil }
        let url = URL(fileURLWithPath: resolvedPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("[Waveform] File missing for track \(trackId): \(url.path)")
            return []
        }
        do {
            let data = try generateWaveform(fromFileAt: url, targetBins: WaveformCodec.binCount, job: job)
            if data.isEmpty {
                print("[Waveform] ⚠️ Generated waveform data is empty for track \(trackId)")
                return nil
            }
            return data
        } catch is CancellationError {
            return nil
        } catch {
            print("[Waveform] ❌ Failed to generate waveform for track \(trackId): \(error)")
            return nil
        }
    }

    // MARK: Writes and status

    private func scheduleFlushLocked(after delay: TimeInterval) {
        let deadline = DispatchTime.now() + delay
        if let current = flushDeadline, current <= deadline { return }
        flushDeadline = deadline
        timerQueue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if let current = self.flushDeadline, current <= DispatchTime.now() {
                self.flushWritesLocked()
            }
            self.lock.unlock()
        }
    }

    /// Hands the buffered results to the database in one batch (written asynchronously).
    private func flushWritesLocked() {
        flushDeadline = nil
        guard !writeBuffer.isEmpty else { return }
        let batch = writeBuffer
        writeBuffer.removeAll(keepingCapacity: true)
        collectionService.storeWaveformResults(batch, generation: generation)
    }

    /// Publishes the number of tracks being analysed at most a few times per second.
    private func scheduleStatusPublish() {
        lock.lock()
        guard !statusPublishScheduled else {
            lock.unlock()
            return
        }
        statusPublishScheduled = true
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusPublishInterval) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.statusPublishScheduled = false
            let count = self.running.count
            self.lock.unlock()
            if self.status.analyzingCount != count {
                self.status.analyzingCount = count
            }
        }
    }

    private func generateWaveform(fromFileAt url: URL, targetBins: Int, job: AnalysisJob) throws -> [Double] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            throw NSError(domain: "Waveform", code: -3, userInfo: [NSLocalizedDescriptionKey: "File does not exist"])
        }

        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let fileSize = attributes[.size] as? Int64 ?? 0
        if fileSize == 0 {
            throw NSError(domain: "Waveform", code: -4, userInfo: [NSLocalizedDescriptionKey: "File is empty"])
        }

        let asset = AVAsset(url: url)
        // Cancelling the job cancels this load, so a slow volume does not hold a worker.
        guard job.attach(asset) else { throw CancellationError() }

        let loadableKey = "tracks"
        let loadableGroup = DispatchGroup()
        loadableGroup.enter()
        asset.loadValuesAsynchronously(forKeys: [loadableKey]) {
            loadableGroup.leave()
        }

        let result = loadableGroup.wait(timeout: .now() + 5.0)
        if job.isCancelled { throw CancellationError() }
        if result == .timedOut {
            print("[Waveform] ❌ Timeout waiting for asset to load")
            throw NSError(domain: "Waveform", code: -6, userInfo: [NSLocalizedDescriptionKey: "Asset loading timeout"])
        }

        var error: NSError?
        let status = asset.statusOfValue(forKey: loadableKey, error: &error)
        if status == .failed {
            print("[Waveform] ❌ Failed to load asset: \(error?.localizedDescription ?? "Unknown error")")
            if let error = error, error.domain == NSCocoaErrorDomain && error.code == 257 {
                print("[Waveform] 🔄 Permission error detected, trying AVAudioFile fallback...")
                return try generateWaveformFallback(fromFileAt: url, targetBins: targetBins, job: job)
            }
            throw error ?? NSError(domain: "Waveform", code: -7, userInfo: [NSLocalizedDescriptionKey: "Asset loading failed"])
        }

        let audioTracks = asset.tracks(withMediaType: .audio)
        guard let track = audioTracks.first else {
            print("[Waveform] ❌ No audio track found, trying fallback...")
            return try generateWaveformFallback(fromFileAt: url, targetBins: targetBins, job: job)
        }

        let reader = try AVAssetReader(asset: asset)
        // Mono float at the file's native sample rate: no stereo doubling, no resample.
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            print("[Waveform] ❌ Cannot add output to reader, trying fallback...")
            return try generateWaveformFallback(fromFileAt: url, targetBins: targetBins, job: job)
        }
        reader.add(output)

        guard reader.startReading() else {
            print("[Waveform] ❌ Failed to start reader, trying fallback...")
            return try generateWaveformFallback(fromFileAt: url, targetBins: targetBins, job: job)
        }

        let sampleRate = sampleRateFor(track: track) ?? Double(track.naturalTimeScale)
        var durationSeconds = CMTimeGetSeconds(asset.duration)
        if !durationSeconds.isFinite || durationSeconds <= 0 {
            durationSeconds = CMTimeGetSeconds(track.timeRange.duration)
        }
        guard durationSeconds.isFinite, durationSeconds > 0, sampleRate > 0 else {
            print("[Waveform] ❌ Invalid duration/sample rate, trying fallback...")
            return try generateWaveformFallback(fromFileAt: url, targetBins: targetBins, job: job)
        }

        let binsCount = max(1, targetBins)
        let totalFrames = max(1, Int((durationSeconds * sampleRate).rounded()))
        var bins = [Float](repeating: 0, count: binsCount)
        var copyScratch: [Float] = []
        var frameIndex = 0

        while reader.status == .reading {
            if job.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let buffer = output.copyNextSampleBuffer() else { break }
            defer { CMSampleBufferInvalidate(buffer) }

            guard let blockBuffer = CMSampleBufferGetDataBuffer(buffer) else { continue }
            withFloatSamples(from: blockBuffer, copyScratch: &copyScratch) { samples, count in
                accumulateMaxMagnitudes(
                    samples: samples,
                    count: count,
                    stride: 1,
                    startFrame: frameIndex,
                    totalFrames: totalFrames,
                    bins: &bins
                )
                frameIndex += count
            }
        }

        if reader.status == .completed || reader.status == .reading {
            return normalizedBins(bins)
        }

        print("[Waveform] ❌ Reader failed with status: \(reader.status.rawValue), trying fallback...")
        if let readerError = reader.error {
            print("[Waveform] ❌ Reader error: \(readerError)")
        }
        return try generateWaveformFallback(fromFileAt: url, targetBins: targetBins, job: job)
    }
    
    private func generateWaveformFallback(fromFileAt url: URL, targetBins: Int, job: AnalysisJob) throws -> [Double] {
        print("[Waveform] 🎵 Using AVAudioFile fallback method...")

        do {
            let audioFile = try AVAudioFile(forReading: url)
            let format = audioFile.processingFormat
            let totalFrames = Int(audioFile.length)
            guard totalFrames > 0 else {
                throw NSError(domain: "Waveform", code: -8, userInfo: [NSLocalizedDescriptionKey: "Audio file has no frames"])
            }

            let chunkFrames: AVAudioFrameCount = 32_768
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
                throw NSError(domain: "Waveform", code: -9, userInfo: [NSLocalizedDescriptionKey: "No channel data"])
            }

            let binsCount = max(1, targetBins)
            var bins = [Float](repeating: 0, count: binsCount)
            let channelCount = Int(format.channelCount)
            var frameIndex = 0

            print("[Waveform] 📊 Fallback: \(totalFrames) frames, \(channelCount) ch, \(format.sampleRate) Hz")

            while frameIndex < totalFrames {
                if job.isCancelled { throw CancellationError() }
                try audioFile.read(into: buffer)
                let framesRead = Int(buffer.frameLength)
                if framesRead <= 0 { break }

                guard let channels = buffer.floatChannelData else {
                    throw NSError(domain: "Waveform", code: -9, userInfo: [NSLocalizedDescriptionKey: "No channel data"])
                }

                let stride = format.isInterleaved ? channelCount : 1
                let channelStep = format.isInterleaved ? 1 : 0
                for ch in 0..<channelCount {
                    let pointer = channels[format.isInterleaved ? 0 : ch].advanced(by: ch * channelStep)
                    accumulateMaxMagnitudes(
                        samples: pointer,
                        count: framesRead,
                        stride: stride,
                        startFrame: frameIndex,
                        totalFrames: totalFrames,
                        bins: &bins
                    )
                }
                frameIndex += framesRead
            }

            return normalizedBins(bins)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            print("[Waveform] ❌ Fallback method also failed: \(error)")
            throw error
        }
    }

    /// Peak-magnitude reduction: one vDSP call per bin-aligned slice.
    private func accumulateMaxMagnitudes(
        samples: UnsafePointer<Float>,
        count: Int,
        stride: Int,
        startFrame: Int,
        totalFrames: Int,
        bins: inout [Float]
    ) {
        let binsCount = bins.count
        guard count > 0, totalFrames > 0, binsCount > 0, stride > 0 else { return }

        var offset = 0
        while offset < count {
            let frame = startFrame + offset
            if frame >= totalFrames {
                var peak: Float = 0
                vDSP_maxmgv(
                    samples.advanced(by: offset * stride),
                    vDSP_Stride(stride),
                    &peak,
                    vDSP_Length(count - offset)
                )
                let last = binsCount - 1
                if peak > bins[last] { bins[last] = peak }
                return
            }

            let bin = min(binsCount - 1, frame * binsCount / totalFrames)
            // Smallest frame at which integer mapping enters the next bin:
            // frame * binsCount / totalFrames >= bin + 1
            let nextBinStart = ((bin + 1) * totalFrames + binsCount - 1) / binsCount
            let sliceEndFrame = min(startFrame + count, max(nextBinStart, frame + 1), totalFrames)
            let sliceCount = sliceEndFrame - frame
            guard sliceCount > 0 else { return }

            var peak: Float = 0
            vDSP_maxmgv(
                samples.advanced(by: offset * stride),
                vDSP_Stride(stride),
                &peak,
                vDSP_Length(sliceCount)
            )
            if peak > bins[bin] { bins[bin] = peak }
            offset += sliceCount
        }
    }

    private func normalizedBins(_ bins: [Float]) -> [Double] {
        let maxVal = bins.max() ?? 1
        guard maxVal > 0 else {
            return [Double](repeating: 0, count: bins.count)
        }
        return bins.map { Double(min(1, max(0, $0 / maxVal))) }
    }

    /// Prefer in-place CMBlockBuffer access; copy only when the buffer is non-contiguous.
    private func withFloatSamples(
        from blockBuffer: CMBlockBuffer,
        copyScratch: inout [Float],
        body: (UnsafePointer<Float>, Int) -> Void
    ) {
        let byteLength = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = byteLength / MemoryLayout<Float>.stride
        guard floatCount > 0 else { return }

        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )

        if status == kCMBlockBufferNoErr, let dataPointer, lengthAtOffset >= byteLength {
            dataPointer.withMemoryRebound(to: Float.self, capacity: floatCount) { pointer in
                body(pointer, floatCount)
            }
            return
        }

        if copyScratch.count < floatCount {
            copyScratch = [Float](repeating: 0, count: floatCount)
        }
        let copyStatus = copyScratch.withUnsafeMutableBytes { raw -> OSStatus in
            guard let destination = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: byteLength,
                destination: destination
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }
        copyScratch.withUnsafeBufferPointer { buffer in
            guard let pointer = buffer.baseAddress else { return }
            body(pointer, floatCount)
        }
    }

    private func sampleRateFor(track: AVAssetTrack) -> Double? {
        for fmt in track.formatDescriptions {
            let desc = fmt as! CMAudioFormatDescription
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                return asbd.mSampleRate
            }
        }
        return nil
    }
}

/// One running analysis. `cancel()` may be called from any thread; the decode loop checks
/// `isCancelled` between buffers.
private final class AnalysisJob {
    let trackId: Int
    let generation: Int
    private let lock = NSLock()
    private var cancelled = false
    private var asset: AVAsset?

    init(trackId: Int, generation: Int) {
        self.trackId = trackId
        self.generation = generation
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let asset = self.asset
        lock.unlock()
        asset?.cancelLoading()
    }

    /// Registers the asset being loaded. Returns `false` if the job is already cancelled.
    func attach(_ asset: AVAsset) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        self.asset = asset
        return true
    }
}

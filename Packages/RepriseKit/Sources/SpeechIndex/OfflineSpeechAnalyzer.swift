import CFFmpeg
import Foundation
import Listening
import PlaybackCore

/// Background read-only audio analysis worker using FFmpeg (`libavformat`/`libavcodec`/`libswresample`)
/// and WebRTC VAD (mode 2).
///
/// Architectural guarantees (Pages 5 & 12):
/// - Reads the file independently in read-only mode; has zero audio output.
/// - Validates `mpv`'s `ff-index` against stream type, codec, language, and channel layout; skips safely if uncertain.
/// - Maintains a moving work budget of 20 s behind the playhead and 5 s ahead, running at `.utility` QoS.
/// - On seeks outside the covered window, cancels in-flight work, flushes decoder, resets VAD, and refills.
/// - Discards decoded PCM samples immediately; keeps only timing spans and compact waveform peaks in RAM.
public final class OfflineSpeechAnalyzer: @unchecked Sendable {
    public static let lookBehind = MediaTime(milliseconds: 20_000)
    public static let lookAhead = MediaTime(milliseconds: 5_000)

    private struct ActiveJob {
        let generation: UInt64
        let sessionID: SessionID
        let trackRevision: TrackRevision
        let filePath: String
        let track: MediaTrack
        let demuxerStartTime: MediaTime
        let denoiseBeforeVAD: Bool
    }

    private let queue = DispatchQueue(label: "com.jamesli.Reprise.speechIndex", qos: .utility)
    private let onSnapshot: @Sendable (SpeechEvidenceSnapshot) -> Void

    private var generation: UInt64 = 0
    private var activeJob: ActiveJob?
    private var decoder: OpaquePointer?
    private var vad: WebRTCVADWrapper?
    private var segmenter: SpeechSegmenter?

    private var playhead: MediaTime = .zero
    private var decodedUpTo: MediaTime?
    private var windowStart: MediaTime?
    private var isDecodingScheduled: Bool = false
    private var reachedEOF: Bool = false

    public init(onSnapshot: @escaping @Sendable (SpeechEvidenceSnapshot) -> Void) {
        self.onSnapshot = onSnapshot
    }

    deinit {
        let dec = decoder
        decoder = nil
        if let dec {
            reprise_audio_decoder_close(dec)
        }
    }

    /// Starts (or restarts) read-only analysis for a specific session and validated audio track.
    public func start(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        filePath: String,
        track: MediaTrack,
        demuxerStartTime: MediaTime,
        initialPosition: MediaTime,
        denoiseBeforeVAD: Bool = false
    ) {
        queue.async { [weak self] in
            self?.startOnQueue(
                sessionID: sessionID,
                trackRevision: trackRevision,
                filePath: filePath,
                track: track,
                demuxerStartTime: demuxerStartTime,
                initialPosition: initialPosition,
                denoiseBeforeVAD: denoiseBeforeVAD
            )
        }
    }

    /// Updates the moving window playhead. Seeks outside the covered window flush & refill cleanly.
    public func updatePlayhead(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        position: MediaTime,
        isSeek: Bool
    ) {
        queue.async { [weak self] in
            self?.updatePlayheadOnQueue(
                sessionID: sessionID,
                trackRevision: trackRevision,
                position: position,
                isSeek: isSeek
            )
        }
    }

    /// Cancels active analysis and releases the read-only FFmpeg file handle.
    public func cancel(sessionID: SessionID? = nil) {
        queue.async { [weak self] in
            self?.cancelOnQueue(sessionID: sessionID)
        }
    }

    /// Synchronous batch analysis helper for deterministic integration testing on local fixtures.
    public static func analyzeSynchronously(
        filePath: String,
        track: MediaTrack,
        sessionID: SessionID = SessionID(rawValue: 1),
        trackRevision: TrackRevision = TrackRevision(rawValue: 1),
        demuxerStartTime: MediaTime = .zero,
        from start: MediaTime = .zero,
        through end: MediaTime,
        denoiseBeforeVAD: Bool = false
    ) -> SpeechEvidenceSnapshot {
        guard let ffIndex = track.ffIndex else {
            return .empty(sessionID: sessionID, trackRevision: trackRevision)
        }
        guard let vad = try? WebRTCVADWrapper(mode: WebRTCVADWrapper.defaultMode) else {
            return .empty(sessionID: sessionID, trackRevision: trackRevision)
        }

        var streamInfo = RepriseAudioStreamInfo()
        var errBuf = [CChar](repeating: 0, count: 256)
        guard let dec = reprise_audio_decoder_open(
            filePath,
            Int32(ffIndex),
            track.codec ?? "",
            track.language ?? "",
            Int32(track.channelCount ?? 0),
            demuxerStartTime.microseconds,
            &streamInfo,
            &errBuf,
            errBuf.count
        ) else {
            return .empty(sessionID: sessionID, trackRevision: trackRevision)
        }
        defer { reprise_audio_decoder_close(dec) }

        if denoiseBeforeVAD {
            Self.attachRNNoisePreFilterIfAvailable(to: dec)
        }

        if start > .zero {
            _ = reprise_audio_decoder_seek(dec, start.microseconds)
        }

        var segmenter = SpeechSegmenter(sessionID: sessionID, trackRevision: trackRevision)
        var frameSamples = [Int16](repeating: 0, count: WebRTCVADWrapper.frameSampleCount)
        var ptsUs: Int64 = 0
        var discontinuity = false

        while true {
            let status = frameSamples.withUnsafeMutableBufferPointer { buf -> Int32 in
                reprise_audio_decoder_read_frame_20ms(dec, buf.baseAddress, &ptsUs, &discontinuity)
            }
            if status < 0 {
                segmenter.invalidate()
                break
            }
            if status == 0 {
                segmenter.finishStream()
                break
            }
            if discontinuity {
                segmenter.invalidate()
                break
            }
            let framePTS = MediaTime(microseconds: ptsUs)
            if framePTS + SpeechSegmenter.frameDuration < start {
                continue
            }
            do {
                let voiced = try vad.isVoiced(samples: frameSamples)
                let rms = computeNormalizedRMS(frameSamples)
                segmenter.ingest(pts: framePTS, isVoiced: voiced, rmsLevel: rms)
            } catch {
                segmenter.invalidate()
                break
            }
            if framePTS >= end {
                break
            }
        }
        return segmenter.snapshot()
    }

    private static func attachRNNoisePreFilterIfAvailable(to dec: OpaquePointer) {
        guard reprise_ffmpeg_has_filter(ListeningGraphBuilder.neuralDenoiserFilterName),
              let modelPath = ListeningGraphBuilder.bundledRNNoiseModelPath,
              let graph = ListeningGraphBuilder.standaloneRNNoiseGraph(
                  modelPath: modelPath,
                  mix: 0.90,
                  channelLayout: "mono",
                  includeHighpass: true
              ) else {
            return
        }
        var fltErr = [CChar](repeating: 0, count: 256)
        _ = reprise_audio_decoder_set_filter_graph(dec, graph, &fltErr, fltErr.count)
    }

    // MARK: - Serial Worker Implementation

    private func startOnQueue(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        filePath: String,
        track: MediaTrack,
        demuxerStartTime: MediaTime,
        initialPosition: MediaTime,
        denoiseBeforeVAD: Bool
    ) {
        teardownResources()
        generation &+= 1
        let currentGen = generation

        // Page 12: Never assume an mpv track ID equals an FFmpeg stream index. Require ff-index.
        guard let ffIndex = track.ffIndex else {
            onSnapshot(.empty(sessionID: sessionID, trackRevision: trackRevision))
            return
        }

        var streamInfo = RepriseAudioStreamInfo()
        var errBuf = [CChar](repeating: 0, count: 256)
        guard let openedDecoder = reprise_audio_decoder_open(
            filePath,
            Int32(ffIndex),
            track.codec ?? "",
            track.language ?? "",
            Int32(track.channelCount ?? 0),
            demuxerStartTime.microseconds,
            &streamInfo,
            &errBuf,
            errBuf.count
        ) else {
            // Validation failed or stream unreadable; skip analysis safely.
            onSnapshot(.empty(sessionID: sessionID, trackRevision: trackRevision))
            return
        }

        guard let createdVAD = try? WebRTCVADWrapper(mode: WebRTCVADWrapper.defaultMode) else {
            reprise_audio_decoder_close(openedDecoder)
            onSnapshot(.empty(sessionID: sessionID, trackRevision: trackRevision))
            return
        }

        if denoiseBeforeVAD {
            Self.attachRNNoisePreFilterIfAvailable(to: openedDecoder)
        }

        self.decoder = openedDecoder
        self.vad = createdVAD
        self.segmenter = SpeechSegmenter(sessionID: sessionID, trackRevision: trackRevision)
        self.activeJob = ActiveJob(
            generation: currentGen,
            sessionID: sessionID,
            trackRevision: trackRevision,
            filePath: filePath,
            track: track,
            demuxerStartTime: demuxerStartTime,
            denoiseBeforeVAD: denoiseBeforeVAD
        )
        self.playhead = initialPosition
        self.reachedEOF = false

        let startTarget = MediaTime(microseconds: Swift.max(0, initialPosition.microseconds - Self.lookBehind.microseconds))
        seekAndResetOnQueue(to: startTarget)
        scheduleDecodeBurst(for: currentGen)
    }

    private func updatePlayheadOnQueue(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        position: MediaTime,
        isSeek: Bool
    ) {
        guard let job = activeJob,
              job.sessionID == sessionID,
              job.trackRevision == trackRevision,
              decoder != nil else {
            return
        }

        playhead = position
        let desiredStart = MediaTime(microseconds: Swift.max(0, position.microseconds - Self.lookBehind.microseconds))
        let desiredEnd = position + Self.lookAhead

        let outsideWindow: Bool
        if let winStart = windowStart, let upTo = decodedUpTo {
            // Seek backwards before covered start or forwards far beyond decoded horizon.
            outsideWindow = isSeek && (position < winStart || position > upTo + MediaTime(seconds: 3.0))
        } else {
            outsideWindow = isSeek
        }

        if outsideWindow {
            seekAndResetOnQueue(to: desiredStart)
            scheduleDecodeBurst(for: job.generation)
        } else if !reachedEOF, (decodedUpTo == nil || (decodedUpTo! < desiredEnd)) {
            scheduleDecodeBurst(for: job.generation)
        }
    }

    private func cancelOnQueue(sessionID: SessionID?) {
        if let sessionID, let job = activeJob, job.sessionID != sessionID {
            return
        }
        generation &+= 1
        teardownResources()
    }

    private func seekAndResetOnQueue(to targetStart: MediaTime) {
        guard let dec = decoder, let vad else { return }
        _ = reprise_audio_decoder_seek(dec, targetStart.microseconds)
        try? vad.reset()
        segmenter?.reset(valid: true)
        windowStart = targetStart
        decodedUpTo = nil
        reachedEOF = false
    }

    private func scheduleDecodeBurst(for expectedGen: UInt64) {
        guard !isDecodingScheduled else { return }
        isDecodingScheduled = true
        queue.async { [weak self] in
            self?.runDecodeBurst(expectedGen: expectedGen)
        }
    }

    private func runDecodeBurst(expectedGen: UInt64) {
        isDecodingScheduled = false
        guard expectedGen == generation,
              let job = activeJob,
              let dec = decoder,
              let vad,
              var seg = segmenter else {
            return
        }

        let targetEnd = playhead + Self.lookAhead
        var frameSamples = [Int16](repeating: 0, count: WebRTCVADWrapper.frameSampleCount)
        var ptsUs: Int64 = 0
        var discontinuity = false

        // Decode in bounded bursts (~25 frames = 0.5 s of audio per turn) to yield CPU to playback.
        let framesPerBurst = 25
        var processed = 0
        var errored = false

        while processed < framesPerBurst {
            if let currentUpTo = decodedUpTo, currentUpTo >= targetEnd {
                break
            }

            let status = frameSamples.withUnsafeMutableBufferPointer { buf -> Int32 in
                reprise_audio_decoder_read_frame_20ms(dec, buf.baseAddress, &ptsUs, &discontinuity)
            }

            if status < 0 {
                seg.invalidate()
                errored = true
                break
            }
            if status == 0 {
                seg.finishStream()
                reachedEOF = true
                break
            }
            if discontinuity {
                seg.invalidate()
                errored = true
                break
            }

            let framePTS = MediaTime(microseconds: ptsUs)
            if let winStart = windowStart, framePTS + SpeechSegmenter.frameDuration < winStart {
                // Fast-forward discarded samples between backward keyframe and desired window start.
                continue
            }

            do {
                let voiced = try vad.isVoiced(samples: frameSamples)
                let rms = Self.computeNormalizedRMS(frameSamples)
                seg.ingest(pts: framePTS, isVoiced: voiced, rmsLevel: rms)
                decodedUpTo = framePTS + SpeechSegmenter.frameDuration
                processed += 1
            } catch {
                seg.invalidate()
                errored = true
                break
            }
        }

        self.segmenter = seg
        let snap = seg.snapshot()
        onSnapshot(snap)

        if !errored && !reachedEOF, let upTo = decodedUpTo, upTo < targetEnd {
            scheduleDecodeBurst(for: job.generation)
        } else if !errored && !reachedEOF && decodedUpTo == nil {
            scheduleDecodeBurst(for: job.generation)
        }
    }

    private func teardownResources() {
        if let dec = decoder {
            reprise_audio_decoder_close(dec)
            decoder = nil
        }
        vad = nil
        segmenter = nil
        activeJob = nil
        decodedUpTo = nil
        windowStart = nil
        isDecodingScheduled = false
        reachedEOF = false
    }

    private static func computeNormalizedRMS(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Double = 0
        for s in samples {
            let norm = Double(s) / 32768.0
            sumSquares += norm * norm
        }
        let rms = sqrt(sumSquares / Double(samples.count))
        // Perceptually scaled curve so normal speech (-24..-10 dBFS) displays cleanly on the waveform.
        let boosted = pow(min(1.0, rms * 3.5), 0.7)
        return Float(min(1.0, max(0.0, boosted)))
    }
}

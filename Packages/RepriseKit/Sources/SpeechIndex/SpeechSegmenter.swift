import Foundation
import PlaybackCore

/// Pure Swift voice-activity segmenter implementing Section 11 ("Replay without subtitles"):
/// - 20 ms frames (320 samples at 16 kHz mono s16le)
/// - Start after 3 voiced frames out of 5, backdating onset to the first voiced frame
/// - Close after 300 ms (15 frames) of silence at the last voiced frame
/// - Merge gaps up to 350 ms
/// - Discard closed spans below 240 ms
/// - Publish a confirmed open span while speech continues
/// - Maintain compact 100 ms RMS peaks in RAM for the Expanded Sound Panel waveform
public struct SpeechSegmenter: Sendable {
    public static let frameDuration = MediaTime(milliseconds: 20)
    public static let onsetWindowFrames = 5
    public static let onsetMinVoicedFrames = 3
    public static let closeSilenceDuration = MediaTime(milliseconds: 300)
    public static let mergeGapLimit = MediaTime(milliseconds: 350)
    public static let minSpanDuration = MediaTime(milliseconds: 240)
    public static let retentionHorizon = MediaTime(milliseconds: 45_000)
    public static let waveformBucketFrames = 5 // 100 ms per bar
    public static let maxWaveformBuckets = 250 // 25 s moving window

    public let sessionID: SessionID
    public let trackRevision: TrackRevision

    private struct FrameSample {
        let pts: MediaTime
        let voiced: Bool
    }

    private var recentFrames: [FrameSample] = []
    private var inSpeech: Bool = false
    private var currentSpeechStart: MediaTime = .zero
    private var lastVoicedEnd: MediaTime = .zero
    private var consecutiveUnvoicedFrames: Int = 0

    private var closedSpans: [SpeechSpan] = []
    private var coveredStart: MediaTime?
    private var coveredEnd: MediaTime?
    private var isValid: Bool = true

    // Compact waveform ring buffer (100 ms buckets)
    private var waveformBuckets: [(pts: MediaTime, peak: Float)] = []
    private var currentBucketStart: MediaTime?
    private var currentBucketMax: Float = 0
    private var currentBucketCount: Int = 0

    public init(sessionID: SessionID, trackRevision: TrackRevision) {
        self.sessionID = sessionID
        self.trackRevision = trackRevision
    }

    public mutating func reset(valid: Bool = true) {
        recentFrames.removeAll(keepingCapacity: true)
        inSpeech = false
        currentSpeechStart = .zero
        lastVoicedEnd = .zero
        consecutiveUnvoicedFrames = 0
        closedSpans.removeAll(keepingCapacity: true)
        coveredStart = nil
        coveredEnd = nil
        isValid = valid
        waveformBuckets.removeAll(keepingCapacity: true)
        currentBucketStart = nil
        currentBucketMax = 0
        currentBucketCount = 0
    }

    public mutating func invalidate() {
        isValid = false
    }

    /// Ingests one 20 ms VAD decision plus optional normalized RMS level (`0...1`) for waveform display.
    public mutating func ingest(pts: MediaTime, isVoiced: Bool, rmsLevel: Float = 0) {
        let frameEnd = pts + Self.frameDuration
        if coveredStart == nil {
            coveredStart = pts
        }
        coveredEnd = frameEnd

        ingestWaveform(pts: pts, rmsLevel: rmsLevel)

        recentFrames.append(FrameSample(pts: pts, voiced: isVoiced))
        if recentFrames.count > Self.onsetWindowFrames {
            recentFrames.removeFirst(recentFrames.count - Self.onsetWindowFrames)
        }

        if !inSpeech {
            let voicedCount = recentFrames.reduce(0) { $0 + ($1.voiced ? 1 : 0) }
            if voicedCount >= Self.onsetMinVoicedFrames,
               let firstVoiced = recentFrames.first(where: { $0.voiced }) {
                inSpeech = true
                currentSpeechStart = firstVoiced.pts
                lastVoicedEnd = (recentFrames.last(where: { $0.voiced })?.pts ?? pts) + Self.frameDuration
                consecutiveUnvoicedFrames = 0

                // Check if this new onset merges directly with the immediately preceding closed span (gap <= 350 ms).
                if let lastClosed = closedSpans.last,
                   let lastEnd = lastClosed.end,
                   currentSpeechStart >= lastEnd,
                   (currentSpeechStart - lastEnd) <= Self.mergeGapLimit {
                    currentSpeechStart = lastClosed.start
                    closedSpans.removeLast()
                }
            }
        } else {
            if isVoiced {
                lastVoicedEnd = frameEnd
                consecutiveUnvoicedFrames = 0
            } else {
                consecutiveUnvoicedFrames += 1
                let silenceUs = Int64(consecutiveUnvoicedFrames) * Self.frameDuration.microseconds
                if silenceUs >= Self.closeSilenceDuration.microseconds {
                    finalizeCurrentSpan()
                }
            }
        }

        pruneOldSpans(relativeTo: frameEnd)
    }

    /// Finalizes any currently open span (e.g. at EOF).
    public mutating func finishStream() {
        if inSpeech {
            finalizeCurrentSpan()
        }
    }

    /// Produces an immutable `SpeechEvidenceSnapshot` containing both closed spans and any active open span.
    public func snapshot() -> SpeechEvidenceSnapshot {
        var allSpans = closedSpans
        if inSpeech {
            // Publish confirmed open span while speech continues (end == nil).
            allSpans.append(SpeechSpan(
                start: currentSpeechStart,
                end: nil,
                trackRevision: trackRevision,
                isConfirmed: true
            ))
        }

        let peaks = waveformBuckets.map(\.peak)
        let waveStart = waveformBuckets.first?.pts ?? (coveredStart ?? .zero)

        return SpeechEvidenceSnapshot(
            sessionID: sessionID,
            trackRevision: trackRevision,
            coveredStart: coveredStart ?? .zero,
            coveredEnd: coveredEnd ?? .zero,
            isValid: isValid && coveredStart != nil && coveredEnd != nil,
            spans: allSpans,
            waveformPeaks: peaks,
            waveformWindowStart: waveStart,
            waveformBucketDuration: MediaTime(milliseconds: Int64(Self.waveformBucketFrames) * 20)
        )
    }

    private mutating func finalizeCurrentSpan() {
        let start = currentSpeechStart
        let end = lastVoicedEnd
        inSpeech = false
        consecutiveUnvoicedFrames = 0
        recentFrames.removeAll(keepingCapacity: true)

        guard end > start else { return }

        // Merge with previous closed span if gap <= 350 ms.
        if let previous = closedSpans.last,
           let prevEnd = previous.end,
           start >= prevEnd,
           (start - prevEnd) <= Self.mergeGapLimit {
            let merged = SpeechSpan(
                start: previous.start,
                end: max(prevEnd, end),
                trackRevision: trackRevision,
                isConfirmed: true
            )
            closedSpans[closedSpans.count - 1] = merged
            return
        }

        // Discard spans shorter than 240 ms.
        guard (end - start) >= Self.minSpanDuration else {
            return
        }

        closedSpans.append(SpeechSpan(
            start: start,
            end: end,
            trackRevision: trackRevision,
            isConfirmed: true
        ))
    }

    private mutating func pruneOldSpans(relativeTo head: MediaTime) {
        let cutoff = MediaTime(microseconds: Swift.max(0, head.microseconds - Self.retentionHorizon.microseconds))
        closedSpans.removeAll { span in
            guard let end = span.end else { return false }
            return end < cutoff
        }
    }

    private mutating func ingestWaveform(pts: MediaTime, rmsLevel: Float) {
        if currentBucketStart == nil {
            currentBucketStart = pts
            currentBucketMax = rmsLevel
            currentBucketCount = 1
        } else {
            currentBucketMax = max(currentBucketMax, rmsLevel)
            currentBucketCount += 1
        }
        if currentBucketCount >= Self.waveformBucketFrames {
            waveformBuckets.append((pts: currentBucketStart ?? pts, peak: min(1.0, max(0.0, currentBucketMax))))
            if waveformBuckets.count > Self.maxWaveformBuckets {
                waveformBuckets.removeFirst(waveformBuckets.count - Self.maxWaveformBuckets)
            }
            currentBucketStart = nil
            currentBucketMax = 0
            currentBucketCount = 0
        }
    }
}

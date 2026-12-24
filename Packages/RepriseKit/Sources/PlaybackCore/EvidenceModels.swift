/// A single observed subtitle cue cached in memory (up to 60 seconds window).
/// A missing `end` is usable only while the cue is currently active.
public struct SubtitleCue: Sendable, Hashable, Identifiable, Codable {
    public let id: String
    public let start: MediaTime
    public let end: MediaTime?
    public let plainText: String
    public let trackRevision: TrackRevision

    public init(
        start: MediaTime,
        end: MediaTime?,
        plainText: String,
        trackRevision: TrackRevision
    ) {
        self.start = start
        self.end = end
        self.plainText = plainText
        self.trackRevision = trackRevision
        self.id = "\(trackRevision.rawValue)-\(start.microseconds)-\(plainText.hashValue)"
    }
}

/// Overlapping subtitle cues combined into a single contiguous interval.
public struct MergedCueInterval: Sendable, Hashable {
    public let start: MediaTime
    public let end: MediaTime?
    public let cues: [SubtitleCue]

    public init(start: MediaTime, end: MediaTime?, cues: [SubtitleCue]) {
        self.start = start
        self.end = end
        self.cues = cues
    }

    public func isActive(at anchor: MediaTime) -> Bool {
        guard start <= anchor else { return false }
        if let end {
            return anchor <= end
        }
        return true
    }
}

/// Confirmed voice activity span from `SpeechIndex` (WebRTC VAD mode 2).
/// `end == nil` indicates a confirmed open span while speech continues.
public struct SpeechSpan: Sendable, Hashable, Codable {
    public let start: MediaTime
    public let end: MediaTime?
    public let trackRevision: TrackRevision
    public let isConfirmed: Bool

    public init(
        start: MediaTime,
        end: MediaTime?,
        trackRevision: TrackRevision,
        isConfirmed: Bool = true
    ) {
        self.start = start
        self.end = end
        self.trackRevision = trackRevision
        self.isConfirmed = isConfirmed
    }

    public func isActive(at anchor: MediaTime) -> Bool {
        guard isConfirmed, start <= anchor else { return false }
        if let end {
            return anchor <= end
        }
        return true
    }
}

/// Read-only snapshot of recent speech spans and waveform peaks kept in RAM only.
public struct SpeechEvidenceSnapshot: Sendable, Hashable {
    public let sessionID: SessionID
    public let trackRevision: TrackRevision
    public let coveredStart: MediaTime
    public let coveredEnd: MediaTime
    public let isValid: Bool
    public let spans: [SpeechSpan]
    /// Normalized RMS peaks (`0.0...1.0`) for the Expanded Sound Panel waveform.
    public let waveformPeaks: [Float]
    public let waveformWindowStart: MediaTime
    public let waveformBucketDuration: MediaTime

    public init(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        coveredStart: MediaTime = .zero,
        coveredEnd: MediaTime = .zero,
        isValid: Bool = false,
        spans: [SpeechSpan] = [],
        waveformPeaks: [Float] = [],
        waveformWindowStart: MediaTime = .zero,
        waveformBucketDuration: MediaTime = MediaTime(milliseconds: 100)
    ) {
        self.sessionID = sessionID
        self.trackRevision = trackRevision
        self.coveredStart = coveredStart
        self.coveredEnd = coveredEnd
        self.isValid = isValid
        self.spans = spans
        self.waveformPeaks = waveformPeaks
        self.waveformWindowStart = waveformWindowStart
        self.waveformBucketDuration = waveformBucketDuration
    }

    public static func empty(sessionID: SessionID = .none, trackRevision: TrackRevision = .initial) -> SpeechEvidenceSnapshot {
        SpeechEvidenceSnapshot(sessionID: sessionID, trackRevision: trackRevision)
    }

    /// Requires valid continuous coverage up to `anchor` (allowing a 120 ms framing slack at the leading edge)
    /// and a zero manual audio delay unless explicitly verified.
    public func hasValidCoverage(
        upTo anchor: MediaTime,
        sessionID expectedSession: SessionID,
        trackRevision expectedRevision: TrackRevision,
        manualAudioDelay: MediaTime
    ) -> Bool {
        guard isValid,
              sessionID == expectedSession,
              trackRevision == expectedRevision,
              manualAudioDelay == .zero else {
            return false
        }
        // Must have decoded up to (within 120ms of) the anchor and covered prior history.
        let leadTolerance = MediaTime(milliseconds: 120)
        return coveredEnd + leadTolerance >= anchor && coveredStart <= anchor
    }
}

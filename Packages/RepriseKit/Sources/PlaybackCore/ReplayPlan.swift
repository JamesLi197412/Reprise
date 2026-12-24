public enum PlaybackIntent: String, Sendable, Hashable, Codable {
    case playing
    case paused
}

public enum ReplaySource: Sendable, Hashable, Codable {
    case textCaption
    case recentSpeech
    case timedRewind(duration: MediaTime)
    case explicitCue
}

public struct ReplayPlan: Sendable, Hashable, Codable {
    public let id: ReplayID
    public let sessionID: SessionID
    public let trackRevision: TrackRevision
    /// Anchor position `A` at the moment `R` was pressed.
    public let anchor: MediaTime
    /// Computed replay seek target `start <= anchor`.
    public let start: MediaTime
    public let source: ReplaySource
    /// Target replay speed (0.85x or slower if user was already slower).
    public let requestedSpeed: Double
    /// Effective listening profile active during replay.
    public let temporaryProfile: ListeningProfile
    /// Whether captions should be revealed temporarily (`On Replay` mode with a selected track).
    public let revealCaptionsTemporarily: Bool
    /// The user's play/pause intent captured at replay initiation.
    public let originPlayIntent: PlaybackIntent

    public init(
        id: ReplayID,
        sessionID: SessionID,
        trackRevision: TrackRevision,
        anchor: MediaTime,
        start: MediaTime,
        source: ReplaySource,
        requestedSpeed: Double,
        temporaryProfile: ListeningProfile,
        revealCaptionsTemporarily: Bool,
        originPlayIntent: PlaybackIntent
    ) {
        self.id = id
        self.sessionID = sessionID
        self.trackRevision = trackRevision
        self.anchor = anchor
        self.start = start
        self.source = source
        self.requestedSpeed = requestedSpeed
        self.temporaryProfile = temporaryProfile
        self.revealCaptionsTemporarily = revealCaptionsTemporarily
        self.originPlayIntent = originPlayIntent
    }

    public var duration: MediaTime {
        MediaTime(microseconds: Swift.max(0, anchor.microseconds - start.microseconds))
    }

    /// Subtle inline feedback badge text per Interaction Design (Page 3):
    /// - Caption/Speech replay: `Replaying · 0.85×`
    /// - Timed rewind: `Last 8 seconds` (actual duration)
    public var feedbackLabel: String {
        switch source {
        case .timedRewind(let rewindDuration):
            let secs = Swift.max(1, Int(rewindDuration.seconds.rounded()))
            return "Last \(secs) \(secs == 1 ? "second" : "seconds")"
        case .textCaption, .recentSpeech, .explicitCue:
            return "Replaying · \(Self.formatSpeed(requestedSpeed))×"
        }
    }

    public static func formatSpeed(_ speed: Double) -> String {
        let roundedTwo = (speed * 100.0).rounded() / 100.0
        if roundedTwo == roundedTwo.rounded() {
            return "\(Int(roundedTwo))"
        }
        let hundredths = Int((roundedTwo * 100.0).rounded()) % 10
        if hundredths == 0 {
            let tenths = Int((roundedTwo * 10.0).rounded())
            return "\(tenths / 10).\(tenths % 10)"
        }
        let intPart = Int(roundedTwo)
        let fracPart = Int((roundedTwo * 100.0).rounded()) % 100
        let fracStr = fracPart < 10 ? "0\(fracPart)" : "\(fracPart)"
        return "\(intPart).\(fracStr)"
    }
}

/// Pure deterministic replay window planner implementing Section 06 ("How Replay chooses a line").
public enum ReplayPlanner {
    public static let minAnchor = MediaTime(milliseconds: 500)
    public static let activeCueMinAge = MediaTime(milliseconds: 600)
    public static let previousCueMaxGap = MediaTime(milliseconds: 2_000)
    public static let noActiveCueMaxGap = MediaTime(milliseconds: 3_000)
    public static let preRoll = MediaTime(milliseconds: 250)
    public static let maxWindow = MediaTime(milliseconds: 12_000)
    public static let minSpan = MediaTime(milliseconds: 500)
    public static let timedRewindLength = MediaTime(milliseconds: 8_000)
    public static let targetReplaySpeed: Double = 0.85

    public struct Input: Sendable {
        public let replayID: ReplayID
        public let sessionID: SessionID
        public let trackRevision: TrackRevision
        public let anchor: MediaTime
        public let isSeekable: Bool
        public let userSpeed: Double
        public let userProfile: ListeningProfile
        public let captionMode: CaptionMode
        public let selectedSubtitleTrack: MediaTrack?
        public let originPlayIntent: PlaybackIntent
        public let observedCues: [SubtitleCue]
        public let speechEvidence: SpeechEvidenceSnapshot
        public let manualAudioDelay: MediaTime
        public let replayEnhancementEnabled: Bool
        public let automaticProfileSwitchingEnabled: Bool

        public init(
            replayID: ReplayID,
            sessionID: SessionID,
            trackRevision: TrackRevision,
            anchor: MediaTime,
            isSeekable: Bool,
            userSpeed: Double,
            userProfile: ListeningProfile,
            captionMode: CaptionMode,
            selectedSubtitleTrack: MediaTrack?,
            originPlayIntent: PlaybackIntent,
            observedCues: [SubtitleCue],
            speechEvidence: SpeechEvidenceSnapshot,
            manualAudioDelay: MediaTime = .zero,
            replayEnhancementEnabled: Bool = true,
            automaticProfileSwitchingEnabled: Bool = true
        ) {
            self.replayID = replayID
            self.sessionID = sessionID
            self.trackRevision = trackRevision
            self.anchor = anchor
            self.isSeekable = isSeekable
            self.userSpeed = userSpeed
            self.userProfile = userProfile
            self.captionMode = captionMode
            self.selectedSubtitleTrack = selectedSubtitleTrack
            self.originPlayIntent = originPlayIntent
            self.observedCues = observedCues
            self.speechEvidence = speechEvidence
            self.manualAudioDelay = manualAudioDelay
            self.replayEnhancementEnabled = replayEnhancementEnabled
            self.automaticProfileSwitchingEnabled = automaticProfileSwitchingEnabled
        }
    }

    /// Computes a deterministic `ReplayPlan` or returns `nil` when `R` must be ignored
    /// (item cannot seek or `anchor < 0.5 s`).
    public static func makePlan(for input: Input) -> ReplayPlan? {
        guard input.isSeekable, input.anchor >= minAnchor else {
            return nil
        }

        let anchor = input.anchor
        let replaySpeed = Swift.min(input.userSpeed, targetReplaySpeed)
        let temporaryProfile: ListeningProfile = {
            guard input.replayEnhancementEnabled, input.automaticProfileSwitchingEnabled else {
                return input.userProfile
            }
            switch input.userProfile {
            case .original: return .dialogue
            case .dialogue: return .dialogue
            case .night: return .night
            case .voiceIsolation: return .voiceIsolation
            }
        }()
        let revealCaptions = (input.captionMode == .onReplay && input.selectedSubtitleTrack != nil)

        // Priority 1: Selected text caption (never used when CaptionMode == .off or bitmap/unselected).
        if input.captionMode != .off,
           let subtitleTrack = input.selectedSubtitleTrack,
           subtitleTrack.isTimedTextTrack {
            let matchingCues = input.observedCues.filter { $0.trackRevision == input.trackRevision }
            let merged = mergeOverlappingCues(matchingCues)
            if let onsetB = selectBestOnset(from: merged, at: anchor),
               let clampedStart = computeClampedStart(onsetB: onsetB, anchor: anchor) {
                return ReplayPlan(
                    id: input.replayID,
                    sessionID: input.sessionID,
                    trackRevision: input.trackRevision,
                    anchor: anchor,
                    start: clampedStart,
                    source: .textCaption,
                    requestedSpeed: replaySpeed,
                    temporaryProfile: temporaryProfile,
                    revealCaptionsTemporarily: revealCaptions,
                    originPlayIntent: input.originPlayIntent
                )
            }
        }

        // Priority 2: Recent confirmed speech spans for selected audio (requires valid coverage up to A).
        if input.speechEvidence.hasValidCoverage(
            upTo: anchor,
            sessionID: input.sessionID,
            trackRevision: input.trackRevision,
            manualAudioDelay: input.manualAudioDelay
        ) {
            let confirmedSpans = input.speechEvidence.spans
                .filter { $0.isConfirmed && $0.trackRevision == input.trackRevision }
                .sorted { $0.start < $1.start }

            if let onsetB = selectBestSpeechOnset(from: confirmedSpans, at: anchor),
               let clampedStart = computeClampedStart(onsetB: onsetB, anchor: anchor) {
                return ReplayPlan(
                    id: input.replayID,
                    sessionID: input.sessionID,
                    trackRevision: input.trackRevision,
                    anchor: anchor,
                    start: clampedStart,
                    source: .recentSpeech,
                    requestedSpeed: replaySpeed,
                    temporaryProfile: temporaryProfile,
                    revealCaptionsTemporarily: revealCaptions,
                    originPlayIntent: input.originPlayIntent
                )
            }
        }

        // Priority 3: Timed rewind (last 8 s, shortened near the beginning).
        let rewindStart = MediaTime(microseconds: Swift.max(0, anchor.microseconds - timedRewindLength.microseconds))
        let rewindDuration = MediaTime(microseconds: anchor.microseconds - rewindStart.microseconds)
        return ReplayPlan(
            id: input.replayID,
            sessionID: input.sessionID,
            trackRevision: input.trackRevision,
            anchor: anchor,
            start: rewindStart,
            source: .timedRewind(duration: rewindDuration),
            requestedSpeed: replaySpeed,
            temporaryProfile: temporaryProfile,
            revealCaptionsTemporarily: revealCaptions,
            originPlayIntent: input.originPlayIntent
        )
    }

    /// Combines overlapping subtitle cues into contiguous intervals.
    /// A missing end is usable only while the cue is current (so open-ended cues are preserved for active checks).
    public static func mergeOverlappingCues(_ cues: [SubtitleCue]) -> [MergedCueInterval] {
        guard !cues.isEmpty else { return [] }
        let sorted = cues.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            let lEnd = lhs.end?.microseconds ?? Int64.max
            let rEnd = rhs.end?.microseconds ?? Int64.max
            return lEnd < rEnd
        }

        var merged: [MergedCueInterval] = []
        for cue in sorted {
            guard let last = merged.last else {
                merged.append(MergedCueInterval(start: cue.start, end: cue.end, cues: [cue]))
                continue
            }

            if let lastEnd = last.end {
                if cue.start <= lastEnd {
                    let combinedEnd: MediaTime?
                    if let cueEnd = cue.end {
                        combinedEnd = Swift.max(lastEnd, cueEnd)
                    } else {
                        combinedEnd = nil
                    }
                    merged[merged.count - 1] = MergedCueInterval(
                        start: last.start,
                        end: combinedEnd,
                        cues: last.cues + [cue]
                    )
                } else {
                    merged.append(MergedCueInterval(start: cue.start, end: cue.end, cues: [cue]))
                }
            } else {
                // Previous cue had no end timestamp; if a new cue starts after it, keep them distinct
                // unless they share the exact start timestamp.
                if cue.start == last.start {
                    merged[merged.count - 1] = MergedCueInterval(
                        start: last.start,
                        end: cue.end,
                        cues: last.cues + [cue]
                    )
                } else {
                    merged.append(MergedCueInterval(start: cue.start, end: cue.end, cues: [cue]))
                }
            }
        }
        return merged
    }

    /// Applies the exact Page 7 timing rules to merged cue intervals:
    /// - Prefer a cue active for at least 0.6 s.
    /// - If the active cue is newer (< 0.6 s), use the previous cue ONLY if it ended within 2 s.
    /// - With no active cue, accept the latest cue ending within 3 s.
    /// - A missing `end` is usable only while the cue is current (most recent open cue).
    private static func selectBestOnset(
        from intervals: [MergedCueInterval],
        at anchor: MediaTime
    ) -> MediaTime? {
        guard !intervals.isEmpty else { return nil }

        // Only the last interval with `end == nil` is treated as currently open.
        let latestStartIndex = intervals.lastIndex(where: { $0.start <= anchor })

        // Find active interval at `anchor`.
        var activeIndex: Int?
        for idx in stride(from: intervals.count - 1, through: 0, by: -1) {
            let interval = intervals[idx]
            if interval.start > anchor { continue }
            if let end = interval.end {
                if anchor <= end {
                    activeIndex = idx
                    break
                }
            } else if idx == latestStartIndex {
                // Missing end is usable ONLY while the cue is current.
                activeIndex = idx
                break
            }
        }

        if let idx = activeIndex {
            let active = intervals[idx]
            let elapsed = anchor - active.start
            if elapsed >= activeCueMinAge {
                return active.start
            }
            // Active cue is newer (< 0.6 s): use previous cue ONLY if it ended within 2 s.
            if idx > 0 {
                for prevIdx in stride(from: idx - 1, through: 0, by: -1) {
                    if let prevEnd = intervals[prevIdx].end, prevEnd <= anchor {
                        if anchor - prevEnd <= previousCueMaxGap {
                            return intervals[prevIdx].start
                        }
                        break
                    }
                }
            }
            // Previous cue did not end within 2 s; do not force a tiny (< 0.6s) brand-new cue
            // unless clamping would still produce >= 0.5s? Spec: "If the active cue is newer,
            // use the previous cue only if it ended within 2 s." -> otherwise fall through to speech/timed rewind!
            return nil
        }

        // No active cue: accept the latest cue ending within 3 s.
        var latestEnded: MergedCueInterval?
        for interval in intervals {
            guard let end = interval.end, end <= anchor else { continue }
            if let currentBest = latestEnded {
                if let currentBestEnd = currentBest.end, end >= currentBestEnd {
                    latestEnded = interval
                }
            } else {
                latestEnded = interval
            }
        }
        if let latest = latestEnded, let end = latest.end, anchor - end <= noActiveCueMaxGap {
            return latest.start
        }
        return nil
    }

    /// Applies the exact same timing rules to confirmed voice spans (including an open span ending at A).
    private static func selectBestSpeechOnset(
        from spans: [SpeechSpan],
        at anchor: MediaTime
    ) -> MediaTime? {
        guard !spans.isEmpty else { return nil }

        let latestStartIndex = spans.lastIndex(where: { $0.start <= anchor })
        var activeIndex: Int?
        for idx in stride(from: spans.count - 1, through: 0, by: -1) {
            let span = spans[idx]
            if span.start > anchor { continue }
            if let end = span.end {
                if anchor <= end {
                    activeIndex = idx
                    break
                }
            } else if idx == latestStartIndex {
                activeIndex = idx
                break
            }
        }

        if let idx = activeIndex {
            let active = spans[idx]
            let elapsed = anchor - active.start
            if elapsed >= activeCueMinAge {
                return active.start
            }
            if idx > 0 {
                for prevIdx in stride(from: idx - 1, through: 0, by: -1) {
                    if let prevEnd = spans[prevIdx].end, prevEnd <= anchor {
                        if anchor - prevEnd <= previousCueMaxGap {
                            return spans[prevIdx].start
                        }
                        break
                    }
                }
            }
            return nil
        }

        var latestEnded: SpeechSpan?
        for span in spans {
            guard let end = span.end, end <= anchor else { continue }
            if let currentBest = latestEnded, let currentBestEnd = currentBest.end {
                if end >= currentBestEnd {
                    latestEnded = span
                }
            } else {
                latestEnded = span
            }
        }
        if let latest = latestEnded, let end = latest.end, anchor - end <= noActiveCueMaxGap {
            return latest.start
        }
        return nil
    }

    /// Spec Page 7:
    /// "For a selected range beginning at B, start at the latest of zero, B minus 250 ms and A minus 12 s.
    /// End at A. If the result would be shorter than 0.5 s, use the timed rewind."
    public static func computeClampedStart(onsetB: MediaTime, anchor: MediaTime) -> MediaTime? {
        let bMinusPreRoll = onsetB.microseconds - preRoll.microseconds
        let aMinusCap = anchor.microseconds - maxWindow.microseconds
        let startUs = Swift.max(0, Swift.max(bMinusPreRoll, aMinusCap))
        let clampedStartUs = Swift.min(startUs, anchor.microseconds)
        if anchor.microseconds - clampedStartUs < minSpan.microseconds {
            return nil
        }
        return MediaTime(microseconds: clampedStartUs)
    }
}

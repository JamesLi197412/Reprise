/// User-initiated actions coming from SwiftUI scenes, menus, and keyboard shortcuts.
public enum Intent: Sendable, Hashable {
    case open(
        filePath: String,
        filename: String,
        fingerprint: MediaFingerprint?,
        resumePosition: MediaTime?,
        rememberedAudioTrack: StableTrackDescriptor?,
        rememberedSubtitleTrack: StableTrackDescriptor?
    )
    case attachExternalSubtitle(filePath: String, title: String? = nil, language: String? = nil)
    case play
    case pause
    case togglePlayPause
    /// Triggered by `R`. `isKeyRepeat` must be `true` for OS held-key auto-repeats (ignored by spec).
    case replayLine(isKeyRepeat: Bool = false)
    /// Replays a specific observed subtitle cue selected from the Recent Lines sidebar.
    case replayObservedCue(SubtitleCue)
    /// Replays an explicit time range selected by dragging across the recent audio waveform.
    case replayRange(start: MediaTime, end: MediaTime)
    /// Triggered by `Esc` during replay (cancels replay and returns to anchor A).
    case cancelReplay
    /// Recovery action shown after 2 s seek timeout.
    case retryReplaySeek
    /// Recovery action shown after 2 s seek timeout (returns cleanly to anchor A).
    case returnFromReplayRecovery
    case seekRelative(delta: MediaTime)
    case seekAbsolute(target: MediaTime)
    case setSpeed(Double)
    /// Volume clamped to `0.0...1.0` (unity maximum per Audio Design spec).
    case setVolume(Double)
    case toggleMute
    case selectAudioTrack(id: Int)
    case selectSubtitleTrack(id: Int?)
    case setCaptionMode(CaptionMode)
    case cycleCaptionMode
    case setListeningProfile(ListeningProfile)
    case setVideoPreset(VideoPreset)
    /// Toggles `Original` and `lastEnhancedProfile` (defaults to `Dialogue` on first comparison).
    case compareSound
    case setAudioDelay(MediaTime)
    case setSubtitleDelay(MediaTime)
    case updatePreferences(UserPreferences)
    case dismissNotice
    case close
}

/// Owned, Sendable events emitted by `MPVAdapter` (never holding borrowed C pointers).
public enum EngineEvent: Sendable, Hashable {
    case capabilitiesDetected(EngineCapabilities)
    case fileLoaded(
        sessionID: SessionID,
        tracks: [MediaTrack],
        duration: MediaTime,
        isSeekable: Bool,
        demuxerStartTime: MediaTime
    )
    case tracksChanged(sessionID: SessionID, tracks: [MediaTrack])
    case positionChanged(sessionID: SessionID, position: MediaTime)
    case pauseStateChanged(sessionID: SessionID, isPaused: Bool)
    case bufferingChanged(sessionID: SessionID, isBuffering: Bool)
    case seekCompleted(sessionID: SessionID)
    case playbackRestart(sessionID: SessionID, position: MediaTime?)
    case commandReply(sessionID: SessionID, requestID: RequestID, succeeded: Bool, errorMessage: String?)
    case subtitleCueObserved(
        sessionID: SessionID,
        rawStart: MediaTime,
        rawEnd: MediaTime?,
        plainText: String
    )
    case decoderStatsChanged(sessionID: SessionID, activeDecoder: String?, droppedFrames: Int64)
    case audioTrackDecodeFailed(sessionID: SessionID, trackID: Int?, reason: String)
    case audioFilterRejected(sessionID: SessionID, profile: ListeningProfile, reason: String)
    case renderBackendChanged(RenderBackendKind, warning: String?)
    case endOfFile(sessionID: SessionID)
    case fileLoadFailed(sessionID: SessionID, filename: String, reason: String)
    case shutdown
}

/// Complete set of inputs accepted by `PlaybackReducer.reduce(state:event:)`.
/// Timeouts and ticks are injected as events so tests advance time deterministically without sleeping.
public enum CoreEvent: Sendable, Hashable {
    case intent(Intent)
    case engine(EngineEvent)
    case speechEvidenceUpdated(SpeechEvidenceSnapshot)
    case replaySeekTimedOut(sessionID: SessionID, replayID: ReplayID)
    case replayBoundaryCheck(sessionID: SessionID, replayID: ReplayID, observedPosition: MediaTime)
    case periodicPersistenceTick(sessionID: SessionID)
}

/// Single named side-effect emitted in deterministic order by `PlaybackReducer`.
public enum Effect: Sendable, Hashable {
    // Engine lifecycle & transport
    case engineLoadFile(sessionID: SessionID, filePath: String, startPaused: Bool)
    case engineStop(sessionID: SessionID)
    case engineAddExternalSubtitle(sessionID: SessionID, filePath: String, title: String?, language: String?)
    case engineSetPaused(sessionID: SessionID, paused: Bool, requestID: RequestID)
    case engineSeek(sessionID: SessionID, target: MediaTime, exact: Bool, replayID: ReplayID?, requestID: RequestID)
    case engineSetSpeed(sessionID: SessionID, speed: Double, requestID: RequestID)
    case engineSetVolume(sessionID: SessionID, volume: Double, muted: Bool)
    case engineSelectAudioTrack(sessionID: SessionID, trackID: Int)
    case engineSelectSubtitleTrack(sessionID: SessionID, trackID: Int?)
    case engineSetSubtitleVisibility(sessionID: SessionID, visible: Bool)
    case engineSetAudioDelay(sessionID: SessionID, delay: MediaTime)
    case engineSetSubtitleDelay(sessionID: SessionID, delay: MediaTime)
    case engineApplyListeningProfile(
        sessionID: SessionID,
        profile: ListeningProfile,
        useManualFade: Bool,
        requestID: RequestID
    )
    case engineApplyVideoPreset(sessionID: SessionID, preset: VideoPreset)
    case engineApplyCaptionAppearance(CaptionAppearanceSettings)
    case engineQueryCurrentPosition(sessionID: SessionID, replayID: ReplayID)

    // Replay timers & high-frequency monitoring (up to 30 Hz during replay)
    case scheduleReplaySeekTimeout(sessionID: SessionID, replayID: ReplayID, afterMilliseconds: Int)
    case cancelReplaySeekTimeout(sessionID: SessionID, replayID: ReplayID)
    case startReplayBoundaryMonitor(sessionID: SessionID, replayID: ReplayID, anchor: MediaTime)
    case stopReplayBoundaryMonitor(sessionID: SessionID, replayID: ReplayID)

    // Background read-only speech analysis worker
    case startSpeechAnalysis(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        filePath: String,
        track: MediaTrack,
        demuxerStartTime: MediaTime,
        initialPosition: MediaTime
    )
    case updateSpeechAnalysisPlayhead(
        sessionID: SessionID,
        trackRevision: TrackRevision,
        position: MediaTime,
        isSeek: Bool
    )
    case cancelSpeechAnalysis(sessionID: SessionID)

    // Local persistence & accessibility
    case persistResumeProgress(
        sessionID: SessionID,
        fingerprint: MediaFingerprint?,
        position: MediaTime,
        duration: MediaTime
    )
    case persistTrackSelection(
        sessionID: SessionID,
        fingerprint: MediaFingerprint?,
        audioTrack: StableTrackDescriptor?,
        subtitleTrack: StableTrackDescriptor?
    )
    case releaseSessionLease(sessionID: SessionID)
    case announceVoiceOver(String)
}

/// Pure, deterministic state machine implementing Reprise's transport and replay contracts
/// (Sections 06, 07, 10, 12, and 13).
///
/// Guarantees:
/// - Media clock (integer microseconds) decides replay completion, never a wall-clock duration timer.
/// - Every command and reply is guarded by `sessionID`, `trackRevision`, `replayID`, and `requestID`.
/// - Temporary replay overrides are never written back to user preferences.
/// - Track changes, manual seeks, Escape, EOF, close, and 2 s timeouts always leave clean state.
public enum PlaybackReducer {
    /// Maximum position distance (150 ms) accepted for an untagged restart event (Page 8).
    public static let seekConfirmationTolerance = MediaTime(milliseconds: 150)
    /// Maximum observed subtitle cue history retained in RAM (60 s, Page 7).
    public static let cueHistoryRetention = MediaTime(milliseconds: 60_000)
    /// Timeout before entering paused replay recovery state (2 s, Page 8).
    public static let replaySeekTimeoutMilliseconds = 2_000

    public static func reduce(state: inout PlayerState, event: CoreEvent) -> [Effect] {
        switch event {
        case .intent(let intent):
            return reduceIntent(state: &state, intent: intent)
        case .engine(let engineEvent):
            return reduceEngineEvent(state: &state, event: engineEvent)
        case .speechEvidenceUpdated(let snapshot):
            guard snapshot.sessionID == state.sessionID,
                  snapshot.trackRevision == state.trackRevision else {
                return []
            }
            state.speechEvidence = snapshot
            return []
        case .replaySeekTimedOut(let sessionID, let replayID):
            return handleReplaySeekTimeout(state: &state, sessionID: sessionID, replayID: replayID)
        case .replayBoundaryCheck(let sessionID, let replayID, let observedPosition):
            return handleReplayBoundaryCheck(
                state: &state,
                sessionID: sessionID,
                replayID: replayID,
                observedPosition: observedPosition
            )
        case .periodicPersistenceTick(let sessionID):
            return handlePersistenceTick(state: &state, sessionID: sessionID)
        }
    }

    // MARK: - Intent Handling

    private static func reduceIntent(state: inout PlayerState, intent: Intent) -> [Effect] {
        switch intent {
        case .open(let filePath, let filename, let fingerprint, let resumePosition, let rememberedAudio, let rememberedSubtitle):
            return handleOpen(
                state: &state,
                filePath: filePath,
                filename: filename,
                fingerprint: fingerprint,
                resumePosition: resumePosition,
                rememberedAudio: rememberedAudio,
                rememberedSubtitle: rememberedSubtitle
            )

        case .attachExternalSubtitle(let filePath, let title, let language):
            guard state.sessionID != .none, state.phase == .ready else { return [] }
            return [.engineAddExternalSubtitle(
                sessionID: state.sessionID,
                filePath: filePath,
                title: title,
                language: language
            )]

        case .play:
            return handlePlay(state: &state)

        case .pause:
            return handlePause(state: &state)

        case .togglePlayPause:
            if state.enginePaused {
                return handlePlay(state: &state)
            } else {
                return handlePause(state: &state)
            }

        case .replayLine(let isKeyRepeat):
            // Spec Page 3 & 8: Ignore OS held-key auto-repeats.
            guard !isKeyRepeat else { return [] }
            return handleReplayLine(state: &state)

        case .replayObservedCue(let cue):
            return handleReplayObservedCue(state: &state, cue: cue)

        case .replayRange(let start, let end):
            return handleReplayExplicitRange(state: &state, start: start, end: end)

        case .cancelReplay:
            return handleCancelReplayToAnchor(state: &state)

        case .retryReplaySeek:
            return handleRetryReplaySeek(state: &state)

        case .returnFromReplayRecovery:
            return handleCancelReplayToAnchor(state: &state)

        case .seekRelative(let delta):
            guard state.phase == .ready, state.isSeekable else { return [] }
            let target = (state.position + delta).clamped(min: .zero, max: state.duration > .zero ? state.duration : nil)
            return handleManualSeek(state: &state, target: target)

        case .seekAbsolute(let target):
            guard state.phase == .ready, state.isSeekable else { return [] }
            let clamped = target.clamped(min: .zero, max: state.duration > .zero ? state.duration : nil)
            return handleManualSeek(state: &state, target: clamped)

        case .setSpeed(let rawSpeed):
            let clamped = Swift.max(0.25, Swift.min(4.0, rawSpeed))
            return handleSetSpeed(state: &state, speed: clamped)

        case .setVolume(let rawVolume):
            // Spec Page 9: Keep app volume at or below unity (0.0...1.0).
            let clamped = Swift.max(0.0, Swift.min(1.0, rawVolume))
            state.volume = clamped
            if clamped > 0 && state.isMuted {
                state.isMuted = false
            }
            guard state.sessionID != .none else { return [] }
            return [.engineSetVolume(sessionID: state.sessionID, volume: state.volume, muted: state.isMuted)]

        case .toggleMute:
            state.isMuted.toggle()
            guard state.sessionID != .none else { return [] }
            return [.engineSetVolume(sessionID: state.sessionID, volume: state.volume, muted: state.isMuted)]

        case .selectAudioTrack(let trackID):
            return handleSelectAudioTrack(state: &state, trackID: trackID)

        case .selectSubtitleTrack(let trackID):
            return handleSelectSubtitleTrack(state: &state, trackID: trackID)

        case .setCaptionMode(let mode):
            return handleSetCaptionMode(state: &state, mode: mode, showNotice: false)

        case .cycleCaptionMode:
            return handleSetCaptionMode(state: &state, mode: state.userCaptionMode.cycled(), showNotice: true)

        case .setListeningProfile(let profile):
            return handleSetListeningProfile(state: &state, profile: profile, showNotice: false)

        case .setVideoPreset(let preset):
            state.userVideoPreset = preset
            state.statusNotice = "Video: \(preset.displayName)"
            guard state.sessionID != .none else { return [] }
            return [.engineApplyVideoPreset(sessionID: state.sessionID, preset: preset)]

        case .compareSound:
            let nextProfile: ListeningProfile = state.userProfile == .original
                ? state.lastEnhancedProfile
                : .original
            return handleSetListeningProfile(state: &state, profile: nextProfile, showNotice: true)

        case .setAudioDelay(let delay):
            state.manualAudioDelay = delay
            state.trackRevision = state.trackRevision.next()
            state.speechEvidence = .empty(sessionID: state.sessionID, trackRevision: state.trackRevision)
            guard state.sessionID != .none else { return [] }
            var effects: [Effect] = [.engineSetAudioDelay(sessionID: state.sessionID, delay: delay)]
            if delay != .zero {
                effects.append(.cancelSpeechAnalysis(sessionID: state.sessionID))
            } else if let media = state.media, let audio = state.selectedAudioTrack {
                effects.append(.startSpeechAnalysis(
                    sessionID: state.sessionID,
                    trackRevision: state.trackRevision,
                    filePath: media.filePath,
                    track: audio,
                    demuxerStartTime: state.demuxerStartTime,
                    initialPosition: state.position
                ))
            }
            return effects

        case .setSubtitleDelay(let delay):
            state.manualSubtitleDelay = delay
            state.trackRevision = state.trackRevision.next()
            // Spec Page 13: Invalidate cue history on subtitle delay changes.
            state.observedCues.removeAll()
            guard state.sessionID != .none else { return [] }
            return [.engineSetSubtitleDelay(sessionID: state.sessionID, delay: delay)]

        case .updatePreferences(let prefs):
            let appearanceChanged = prefs.captionAppearance != state.preferences.captionAppearance
            state.preferences = prefs
            var effects: [Effect] = []
            if appearanceChanged {
                effects.append(.engineApplyCaptionAppearance(prefs.captionAppearance))
            }
            return effects

        case .dismissNotice:
            state.statusNotice = nil
            state.recoverableError = nil
            return []

        case .close:
            return handleClose(state: &state)
        }
    }

    // MARK: - Open & Close

    private static func handleOpen(
        state: inout PlayerState,
        filePath: String,
        filename: String,
        fingerprint: MediaFingerprint?,
        resumePosition: MediaTime?,
        rememberedAudio: StableTrackDescriptor?,
        rememberedSubtitle: StableTrackDescriptor?
    ) -> [Effect] {
        var effects: [Effect] = []

        // Clean up any existing session before opening the replacement file.
        if state.sessionID != .none {
            let oldSession = state.sessionID
            if let oldPlan = state.replayState.activePlan {
                effects.append(.cancelReplaySeekTimeout(sessionID: oldSession, replayID: oldPlan.id))
                effects.append(.stopReplayBoundaryMonitor(sessionID: oldSession, replayID: oldPlan.id))
            }
            // Persist current file's resume point (anchor if replaying) before replacing.
            if let oldMedia = state.media, state.phase == .ready {
                let savePos = state.replayState.activePlan?.anchor ?? state.position
                effects.append(.persistResumeProgress(
                    sessionID: oldSession,
                    fingerprint: oldMedia.fingerprint,
                    position: savePos,
                    duration: state.duration
                ))
            }
            effects.append(.cancelSpeechAnalysis(sessionID: oldSession))
            effects.append(.engineStop(sessionID: oldSession))
            effects.append(.releaseSessionLease(sessionID: oldSession))
        }

        let newSession = state.allocateSessionID()
        state.sessionID = newSession
        state.trackRevision = .initial
        state.phase = .loading(filename: filename)
        state.media = LoadedMediaContext(
            sessionID: newSession,
            filePath: filePath,
            filename: filename,
            fingerprint: fingerprint,
            resumePosition: resumePosition,
            rememberedAudioTrack: rememberedAudio,
            rememberedSubtitleTrack: rememberedSubtitle
        )

        // Spec Page 8: Initial state on a new file is Original at 1x with On Replay captions,
        // unless the viewer has saved different defaults.
        state.tracks = []
        state.selectedAudioTrackID = nil
        state.selectedSubtitleTrackID = nil
        state.audioStatus = .healthy
        state.position = .zero
        state.duration = .zero
        state.isSeekable = false
        state.demuxerStartTime = .zero
        state.playbackIntent = .playing
        state.enginePaused = true
        state.isBuffering = false
        state.reachedEOF = false

        state.userSpeed = state.preferences.defaultSpeed
        state.userProfile = state.preferences.defaultListeningProfile
        state.lastEnhancedProfile = state.preferences.defaultListeningProfile.isEnhanced
            ? state.preferences.defaultListeningProfile
            : .dialogue
        state.userVideoPreset = state.preferences.defaultVideoPreset
        state.userCaptionMode = state.preferences.defaultCaptionMode
        state.manualAudioDelay = .zero
        state.manualSubtitleDelay = .zero

        state.appliedSpeed = state.userSpeed
        state.appliedProfile = .original
        state.appliedSubtitlesVisible = false
        state.replayState = .inactive
        state.observedCues.removeAll()
        state.speechEvidence = .empty(sessionID: newSession, trackRevision: state.trackRevision)
        state.statusNotice = nil
        state.recoverableError = nil

        // Spec Page 6: Pass authorized local path to loadfile and start paused.
        effects.append(.engineLoadFile(sessionID: newSession, filePath: filePath, startPaused: true))
        return effects
    }

    private static func handleClose(state: inout PlayerState) -> [Effect] {
        guard state.sessionID != .none else { return [] }
        let oldSession = state.sessionID
        var effects: [Effect] = []

        if let plan = state.replayState.activePlan {
            effects.append(.cancelReplaySeekTimeout(sessionID: oldSession, replayID: plan.id))
            effects.append(.stopReplayBoundaryMonitor(sessionID: oldSession, replayID: plan.id))
        }
        if let media = state.media, state.phase == .ready {
            let savePos = state.replayState.activePlan?.anchor ?? state.position
            effects.append(.persistResumeProgress(
                sessionID: oldSession,
                fingerprint: media.fingerprint,
                position: savePos,
                duration: state.duration
            ))
        }

        effects.append(.cancelSpeechAnalysis(sessionID: oldSession))
        effects.append(.engineStop(sessionID: oldSession))
        effects.append(.releaseSessionLease(sessionID: oldSession))

        state.sessionID = .none
        state.phase = .idle
        state.media = nil
        state.tracks = []
        state.selectedAudioTrackID = nil
        state.selectedSubtitleTrackID = nil
        state.audioStatus = .healthy
        state.position = .zero
        state.duration = .zero
        state.isSeekable = false
        state.playbackIntent = .paused
        state.enginePaused = true
        state.isBuffering = false
        state.reachedEOF = false
        state.replayState = .inactive
        state.observedCues.removeAll()
        state.speechEvidence = .empty()
        state.statusNotice = nil
        state.recoverableError = nil
        return effects
    }

    // MARK: - Play / Pause

    private static func handlePlay(state: inout PlayerState) -> [Effect] {
        guard state.phase == .ready, state.sessionID != .none else { return [] }

        switch state.replayState {
        case .inactive:
            state.playbackIntent = .playing
            state.reachedEOF = false
            let req = state.allocateRequestID()
            return [.engineSetPaused(sessionID: state.sessionID, paused: false, requestID: req)]

        case .seeking:
            // Seeking will unpause once positioned; record user's deliberate play intent.
            state.playbackIntent = .playing
            return []

        case .replaying(let plan, _, let ovProfile, let ovSpeed, let ovCaption):
            // Spec Page 8: A deliberate resume during replay changes final play intent to playing.
            state.playbackIntent = .playing
            state.replayState = .replaying(
                plan: plan,
                userChangedPlayIntent: true,
                userOverrodeProfile: ovProfile,
                userOverrodeSpeed: ovSpeed,
                userOverrodeCaptionMode: ovCaption
            )
            let req = state.allocateRequestID()
            return [.engineSetPaused(sessionID: state.sessionID, paused: false, requestID: req)]

        case .recoveryPaused:
            // Resume from recovery by retrying the seek cleanly.
            return handleRetryReplaySeek(state: &state)
        }
    }

    private static func handlePause(state: inout PlayerState) -> [Effect] {
        guard state.phase == .ready, state.sessionID != .none else { return [] }
        var effects: [Effect] = []

        switch state.replayState {
        case .inactive:
            state.playbackIntent = .paused
            let req = state.allocateRequestID()
            effects.append(.engineSetPaused(sessionID: state.sessionID, paused: true, requestID: req))
            if let media = state.media {
                effects.append(.persistResumeProgress(
                    sessionID: state.sessionID,
                    fingerprint: media.fingerprint,
                    position: state.position,
                    duration: state.duration
                ))
            }

        case .seeking:
            // Keep seeking paused; preserve replay interval.
            let req = state.allocateRequestID()
            effects.append(.engineSetPaused(sessionID: state.sessionID, paused: true, requestID: req))

        case .replaying(let plan, _, _, _, _):
            // Spec Page 3 & 8: During replay, pause freezes progress and preserves the replay interval.
            let req = state.allocateRequestID()
            effects.append(.engineSetPaused(sessionID: state.sessionID, paused: true, requestID: req))
            if let media = state.media {
                effects.append(.persistResumeProgress(
                    sessionID: state.sessionID,
                    fingerprint: media.fingerprint,
                    position: plan.anchor,
                    duration: state.duration
                ))
            }

        case .recoveryPaused:
            break
        }
        return effects
    }

    // MARK: - Replay Lifecycle (Section 06 & 07)

    private static func handleReplayLine(state: inout PlayerState) -> [Effect] {
        guard state.phase == .ready, state.isSeekable, state.sessionID != .none else {
            return []
        }

        switch state.replayState {
        case .inactive:
            let replayID = state.allocateReplayID()
            let input = ReplayPlanner.Input(
                replayID: replayID,
                sessionID: state.sessionID,
                trackRevision: state.trackRevision,
                anchor: state.position,
                isSeekable: state.isSeekable,
                userSpeed: state.userSpeed,
                userProfile: state.userProfile,
                captionMode: state.userCaptionMode,
                selectedSubtitleTrack: state.selectedSubtitleTrack,
                originPlayIntent: state.enginePaused ? .paused : .playing,
                observedCues: state.observedCues,
                speechEvidence: state.speechEvidence,
                manualAudioDelay: state.manualAudioDelay,
                replayEnhancementEnabled: state.preferences.replayEnhancementEnabled,
                automaticProfileSwitchingEnabled: state.preferences.automaticReplayProfileSwitchingEnabled && state.capabilities.audioFiltersAvailable
            )
            guard let plan = ReplayPlanner.makePlan(for: input) else {
                return []
            }
            return beginReplaySeek(state: &state, plan: plan, announce: true)

        case .seeking(let plan, let seekReq, let hasReply, let hasRestart, let confirmedPos, _):
            // Spec Page 8: "R while active: Restart the existing interval with the same anchor.
            // Coalesce pending restarts."
            state.replayState = .seeking(
                plan: plan,
                seekRequestID: seekReq,
                receivedCommandReply: hasReply,
                receivedRestart: hasRestart,
                confirmedPosition: confirmedPos,
                pendingRestartRequested: true
            )
            return []

        case .replaying(let existingPlan, let userChangedPlayIntent, _, _, _):
            // Restart existing interval with the exact SAME anchor A and start!
            let nextReplayID = state.allocateReplayID()
            let restartedPlan = ReplayPlan(
                id: nextReplayID,
                sessionID: state.sessionID,
                trackRevision: state.trackRevision,
                anchor: existingPlan.anchor,
                start: existingPlan.start,
                source: existingPlan.source,
                requestedSpeed: Swift.min(state.userSpeed, ReplayPlanner.targetReplaySpeed),
                temporaryProfile: computeTemporaryProfile(state: state),
                revealCaptionsTemporarily: state.userCaptionMode == .onReplay && state.selectedSubtitleTrack != nil,
                originPlayIntent: userChangedPlayIntent ? .playing : existingPlan.originPlayIntent
            )
            var effects: [Effect] = [
                .stopReplayBoundaryMonitor(sessionID: state.sessionID, replayID: existingPlan.id)
            ]
            effects.append(contentsOf: beginReplaySeek(state: &state, plan: restartedPlan, announce: false))
            return effects

        case .recoveryPaused:
            return handleRetryReplaySeek(state: &state)
        }
    }

    private static func handleReplayObservedCue(state: inout PlayerState, cue: SubtitleCue) -> [Effect] {
        guard state.phase == .ready, state.isSeekable, state.sessionID != .none else { return [] }
        let anchor = cue.end ?? Swift.max(cue.start + MediaTime(seconds: 2.0), state.position)
        let boundedAnchor = state.duration > .zero ? anchor.clamped(min: cue.start, max: state.duration) : anchor
        let start = MediaTime(microseconds: Swift.max(0, cue.start.microseconds - ReplayPlanner.preRoll.microseconds))

        var effects: [Effect] = []
        if let active = state.replayState.activePlan {
            effects.append(.cancelReplaySeekTimeout(sessionID: state.sessionID, replayID: active.id))
            effects.append(.stopReplayBoundaryMonitor(sessionID: state.sessionID, replayID: active.id))
        }

        let replayID = state.allocateReplayID()
        let plan = ReplayPlan(
            id: replayID,
            sessionID: state.sessionID,
            trackRevision: state.trackRevision,
            anchor: boundedAnchor,
            start: start,
            source: .explicitCue,
            requestedSpeed: Swift.min(state.userSpeed, ReplayPlanner.targetReplaySpeed),
            temporaryProfile: computeTemporaryProfile(state: state),
            revealCaptionsTemporarily: state.userCaptionMode == .onReplay && state.selectedSubtitleTrack != nil,
            originPlayIntent: state.enginePaused ? .paused : .playing
        )
        effects.append(contentsOf: beginReplaySeek(state: &state, plan: plan, announce: true))
        return effects
    }

    private static func handleReplayExplicitRange(
        state: inout PlayerState,
        start rawStart: MediaTime,
        end rawEnd: MediaTime
    ) -> [Effect] {
        guard state.phase == .ready, state.isSeekable, state.sessionID != .none else { return [] }
        let upperBound: MediaTime? = state.duration > .zero ? state.duration : nil
        let clampedStart = Swift.min(rawStart, rawEnd).clamped(min: .zero, max: upperBound)
        let clampedEnd = Swift.max(rawStart, rawEnd).clamped(min: clampedStart, max: upperBound)
        guard clampedEnd - clampedStart >= MediaTime(milliseconds: 250) else {
            return handleManualSeek(state: &state, target: clampedStart)
        }

        var effects: [Effect] = []
        if let active = state.replayState.activePlan {
            effects.append(.cancelReplaySeekTimeout(sessionID: state.sessionID, replayID: active.id))
            effects.append(.stopReplayBoundaryMonitor(sessionID: state.sessionID, replayID: active.id))
        }

        let replayID = state.allocateReplayID()
        let plan = ReplayPlan(
            id: replayID,
            sessionID: state.sessionID,
            trackRevision: state.trackRevision,
            anchor: clampedEnd,
            start: clampedStart,
            source: .explicitCue,
            requestedSpeed: Swift.min(state.userSpeed, ReplayPlanner.targetReplaySpeed),
            temporaryProfile: computeTemporaryProfile(state: state),
            revealCaptionsTemporarily: state.userCaptionMode == .onReplay && state.selectedSubtitleTrack != nil,
            originPlayIntent: state.enginePaused ? .paused : .playing
        )
        effects.append(contentsOf: beginReplaySeek(state: &state, plan: plan, announce: true))
        return effects
    }

    private static func beginReplaySeek(
        state: inout PlayerState,
        plan: ReplayPlan,
        announce: Bool
    ) -> [Effect] {
        var effects: [Effect] = []
        let session = state.sessionID

        // Spec Page 8 & 11: Pause first, apply temporary policies while paused, then issue single exact seek.
        let pauseReq = state.allocateRequestID()
        effects.append(.engineSetPaused(sessionID: session, paused: true, requestID: pauseReq))

        if state.appliedSpeed != plan.requestedSpeed {
            let speedReq = state.allocateRequestID()
            state.appliedSpeed = plan.requestedSpeed
            effects.append(.engineSetSpeed(sessionID: session, speed: plan.requestedSpeed, requestID: speedReq))
        }

        if state.appliedProfile != plan.temporaryProfile {
            let profileReq = state.allocateRequestID()
            state.appliedProfile = plan.temporaryProfile
            effects.append(.engineApplyListeningProfile(
                sessionID: session,
                profile: plan.temporaryProfile,
                useManualFade: false,
                requestID: profileReq
            ))
        }

        let shouldShowCaptions = plan.revealCaptionsTemporarily || (state.userCaptionMode == .always && state.selectedSubtitleTrack != nil)
        if state.appliedSubtitlesVisible != shouldShowCaptions {
            state.appliedSubtitlesVisible = shouldShowCaptions
            effects.append(.engineSetSubtitleVisibility(sessionID: session, visible: shouldShowCaptions))
        }

        let seekReq = state.allocateRequestID()
        state.replayState = .seeking(
            plan: plan,
            seekRequestID: seekReq,
            receivedCommandReply: false,
            receivedRestart: false,
            confirmedPosition: nil,
            pendingRestartRequested: false
        )

        effects.append(.engineSeek(
            sessionID: session,
            target: plan.start,
            exact: true,
            replayID: plan.id,
            requestID: seekReq
        ))
        effects.append(.scheduleReplaySeekTimeout(
            sessionID: session,
            replayID: plan.id,
            afterMilliseconds: replaySeekTimeoutMilliseconds
        ))
        if announce {
            effects.append(.announceVoiceOver(plan.feedbackLabel))
        }
        return effects
    }

    private static func handleRetryReplaySeek(state: inout PlayerState) -> [Effect] {
        guard case .recoveryPaused(let plan, _) = state.replayState, state.sessionID != .none else {
            return []
        }
        let nextID = state.allocateReplayID()
        let retryPlan = ReplayPlan(
            id: nextID,
            sessionID: state.sessionID,
            trackRevision: state.trackRevision,
            anchor: plan.anchor,
            start: plan.start,
            source: plan.source,
            requestedSpeed: plan.requestedSpeed,
            temporaryProfile: plan.temporaryProfile,
            revealCaptionsTemporarily: plan.revealCaptionsTemporarily,
            originPlayIntent: plan.originPlayIntent
        )
        return beginReplaySeek(state: &state, plan: retryPlan, announce: false)
    }

    private static func handleCancelReplayToAnchor(state: inout PlayerState) -> [Effect] {
        guard let plan = state.replayState.activePlan, state.sessionID != .none else {
            return []
        }
        let session = state.sessionID
        let originWasPaused = plan.originPlayIntent == .paused
        var effects = clearReplayOverrides(state: &state, plan: plan)

        // Spec Page 3 & 8: Esc cancels replay and seeks back to original anchor A.
        let seekReq = state.allocateRequestID()
        effects.append(.engineSeek(
            sessionID: session,
            target: plan.anchor,
            exact: true,
            replayID: nil,
            requestID: seekReq
        ))
        let pauseReq = state.allocateRequestID()
        effects.append(.engineSetPaused(sessionID: session, paused: originWasPaused, requestID: pauseReq))
        state.playbackIntent = originWasPaused ? .paused : .playing
        return effects
    }

    private static func handleManualSeek(state: inout PlayerState, target: MediaTime) -> [Effect] {
        guard state.sessionID != .none else { return [] }
        let session = state.sessionID
        var effects: [Effect] = []

        if let plan = state.replayState.activePlan {
            effects.append(contentsOf: clearReplayOverrides(state: &state, plan: plan))
        }

        state.position = target
        state.reachedEOF = false
        let req = state.allocateRequestID()
        effects.append(.engineSeek(sessionID: session, target: target, exact: false, replayID: nil, requestID: req))
        effects.append(.updateSpeechAnalysisPlayhead(
            sessionID: session,
            trackRevision: state.trackRevision,
            position: target,
            isSeek: true
        ))
        return effects
    }

    private static func handleReplaySeekTimeout(
        state: inout PlayerState,
        sessionID: SessionID,
        replayID: ReplayID
    ) -> [Effect] {
        guard sessionID == state.sessionID,
              case .seeking(let plan, _, _, _, _, _) = state.replayState,
              plan.id == replayID else {
            return []
        }

        // Spec Page 8: After 2 s without confirmed positioning, pause, show Retry and Return,
        // and keep the original anchor available for recovery.
        state.replayState = .recoveryPaused(
            plan: plan,
            reason: "Replay seek timed out before positioning was confirmed."
        )
        let pauseReq = state.allocateRequestID()
        return [.engineSetPaused(sessionID: sessionID, paused: true, requestID: pauseReq)]
    }

    private static func handleReplayBoundaryCheck(
        state: inout PlayerState,
        sessionID: SessionID,
        replayID: ReplayID,
        observedPosition: MediaTime
    ) -> [Effect] {
        guard sessionID == state.sessionID,
              case .replaying(let plan, let userChangedPlayIntent, _, _, _) = state.replayState,
              plan.id == replayID else {
            return []
        }

        state.position = observedPosition
        guard observedPosition >= plan.anchor else {
            return []
        }

        // Spec Page 8: Play until the first observed position at or beyond A.
        // Remove the replay override WITHOUT seeking again!
        var effects = clearReplayOverrides(state: &state, plan: plan)

        // A paused origin pauses at A unless the user deliberately resumed during replay.
        if plan.originPlayIntent == .paused && !userChangedPlayIntent {
            let pauseReq = state.allocateRequestID()
            state.playbackIntent = .paused
            effects.append(.engineSetPaused(sessionID: sessionID, paused: true, requestID: pauseReq))
        }
        return effects
    }

    /// Removes temporary replay overrides ONCE and restores the user's latest choices.
    private static func clearReplayOverrides(
        state: inout PlayerState,
        plan: ReplayPlan
    ) -> [Effect] {
        let session = state.sessionID
        state.replayState = .inactive
        var effects: [Effect] = [
            .cancelReplaySeekTimeout(sessionID: session, replayID: plan.id),
            .stopReplayBoundaryMonitor(sessionID: session, replayID: plan.id)
        ]

        if state.appliedSpeed != state.userSpeed {
            let req = state.allocateRequestID()
            state.appliedSpeed = state.userSpeed
            effects.append(.engineSetSpeed(sessionID: session, speed: state.userSpeed, requestID: req))
        }

        if state.appliedProfile != state.userProfile {
            let req = state.allocateRequestID()
            state.appliedProfile = state.userProfile
            effects.append(.engineApplyListeningProfile(
                sessionID: session,
                profile: state.userProfile,
                useManualFade: false,
                requestID: req
            ))
        }

        let desiredCaptionVisible = (state.userCaptionMode == .always && state.selectedSubtitleTrack != nil)
        if state.appliedSubtitlesVisible != desiredCaptionVisible {
            state.appliedSubtitlesVisible = desiredCaptionVisible
            effects.append(.engineSetSubtitleVisibility(sessionID: session, visible: desiredCaptionVisible))
        }

        return effects
    }

    // MARK: - Speed, Sound, Captions & Tracks

    private static func handleSetSpeed(state: inout PlayerState, speed: Double) -> [Effect] {
        state.userSpeed = speed

        // Spec Page 8: An explicit speed change during replay overrides the temporary value immediately.
        if case .replaying(let plan, let changedPlay, let ovProfile, _, let ovCaption) = state.replayState {
            state.replayState = .replaying(
                plan: plan,
                userChangedPlayIntent: changedPlay,
                userOverrodeProfile: ovProfile,
                userOverrodeSpeed: true,
                userOverrodeCaptionMode: ovCaption
            )
        }

        guard state.sessionID != .none else { return [] }
        state.appliedSpeed = speed
        let req = state.allocateRequestID()
        return [.engineSetSpeed(sessionID: state.sessionID, speed: speed, requestID: req)]
    }

    private static func handleSetListeningProfile(
        state: inout PlayerState,
        profile: ListeningProfile,
        showNotice: Bool
    ) -> [Effect] {
        if profile.isEnhanced && !state.capabilities.audioFiltersAvailable {
            state.statusNotice = "Audio filters unavailable in this build (\(state.capabilities.missingAudioFilters.joined(separator: ", ")))."
            return []
        }
        if profile.requiresNeuralDenoiser && !state.capabilities.neuralDenoiserAvailable {
            state.statusNotice = "Neural voice isolation unavailable (missing arnndn filter or RNNoise model)."
            return []
        }

        state.userProfile = profile
        if profile.isEnhanced {
            state.lastEnhancedProfile = profile
        }
        if showNotice {
            state.statusNotice = "Sound: \(profile.displayName)"
        }

        // Spec Page 8: An explicit profile change during replay overrides the temporary value immediately.
        if case .replaying(let plan, let changedPlay, _, let ovSpeed, let ovCaption) = state.replayState {
            state.replayState = .replaying(
                plan: plan,
                userChangedPlayIntent: changedPlay,
                userOverrodeProfile: true,
                userOverrodeSpeed: ovSpeed,
                userOverrodeCaptionMode: ovCaption
            )
        }

        guard state.sessionID != .none else { return [] }
        state.appliedProfile = profile
        let req = state.allocateRequestID()
        return [.engineApplyListeningProfile(
            sessionID: state.sessionID,
            profile: profile,
            useManualFade: true,
            requestID: req
        )]
    }

    private static func handleSetCaptionMode(
        state: inout PlayerState,
        mode: CaptionMode,
        showNotice: Bool
    ) -> [Effect] {
        state.userCaptionMode = mode
        if showNotice {
            state.statusNotice = "Captions: \(mode.displayName)"
        }

        if case .replaying(let plan, let changedPlay, let ovProfile, let ovSpeed, _) = state.replayState {
            state.replayState = .replaying(
                plan: plan,
                userChangedPlayIntent: changedPlay,
                userOverrodeProfile: ovProfile,
                userOverrodeSpeed: ovSpeed,
                userOverrodeCaptionMode: true
            )
        }

        guard state.sessionID != .none else { return [] }
        let visible = (mode == .always && state.selectedSubtitleTrack != nil)
        state.appliedSubtitlesVisible = visible
        return [.engineSetSubtitleVisibility(sessionID: state.sessionID, visible: visible)]
    }

    private static func handleSelectAudioTrack(state: inout PlayerState, trackID: Int) -> [Effect] {
        guard state.sessionID != .none,
              let track = state.tracks.first(where: { $0.kind == .audio && $0.id == trackID }) else {
            return []
        }

        var effects: [Effect] = []
        // Spec Page 8: Track change cancels replay, clears stale evidence, switches at current position.
        if let plan = state.replayState.activePlan {
            effects.append(contentsOf: clearReplayOverrides(state: &state, plan: plan))
        }

        state.selectedAudioTrackID = trackID
        state.audioStatus = .healthy
        state.trackRevision = state.trackRevision.next()
        state.speechEvidence = .empty(sessionID: state.sessionID, trackRevision: state.trackRevision)

        effects.append(.cancelSpeechAnalysis(sessionID: state.sessionID))
        effects.append(.engineSelectAudioTrack(sessionID: state.sessionID, trackID: trackID))

        if let media = state.media {
            effects.append(.persistTrackSelection(
                sessionID: state.sessionID,
                fingerprint: media.fingerprint,
                audioTrack: track.stableDescriptor,
                subtitleTrack: state.selectedSubtitleTrack?.stableDescriptor
            ))
            if state.manualAudioDelay == .zero {
                effects.append(.startSpeechAnalysis(
                    sessionID: state.sessionID,
                    trackRevision: state.trackRevision,
                    filePath: media.filePath,
                    track: track,
                    demuxerStartTime: state.demuxerStartTime,
                    initialPosition: state.position
                ))
            }
        }
        return effects
    }

    private static func handleSelectSubtitleTrack(state: inout PlayerState, trackID: Int?) -> [Effect] {
        guard state.sessionID != .none else { return [] }
        let chosenTrack: MediaTrack? = trackID.flatMap { id in
            state.tracks.first { $0.kind == .subtitle && $0.id == id }
        }

        var effects: [Effect] = []
        if let plan = state.replayState.activePlan {
            effects.append(contentsOf: clearReplayOverrides(state: &state, plan: plan))
        }

        state.selectedSubtitleTrackID = chosenTrack?.id
        state.trackRevision = state.trackRevision.next()
        // Spec Page 4 & 13: Recompute replay candidates & clear stale cue history on track change.
        state.observedCues.removeAll()

        effects.append(.engineSelectSubtitleTrack(sessionID: state.sessionID, trackID: chosenTrack?.id))
        let visible = (state.userCaptionMode == .always && chosenTrack != nil)
        state.appliedSubtitlesVisible = visible
        effects.append(.engineSetSubtitleVisibility(sessionID: state.sessionID, visible: visible))

        if let media = state.media {
            effects.append(.persistTrackSelection(
                sessionID: state.sessionID,
                fingerprint: media.fingerprint,
                audioTrack: state.selectedAudioTrack?.stableDescriptor,
                subtitleTrack: chosenTrack?.stableDescriptor
            ))
        }
        return effects
    }

    // MARK: - Engine Events

    private static func reduceEngineEvent(state: inout PlayerState, event: EngineEvent) -> [Effect] {
        switch event {
        case .capabilitiesDetected(let caps):
            state.capabilities = caps
            if !caps.audioFiltersAvailable && state.userProfile.isEnhanced {
                state.userProfile = .original
                state.appliedProfile = .original
            } else if state.userProfile.requiresNeuralDenoiser && !caps.neuralDenoiserAvailable {
                state.userProfile = caps.audioFiltersAvailable ? .dialogue : .original
                state.appliedProfile = .original
            }
            return []

        case .fileLoaded(let sessionID, let tracks, let duration, let isSeekable, let demuxerStartTime):
            guard sessionID == state.sessionID else { return [] }
            return handleFileLoaded(
                state: &state,
                tracks: tracks,
                duration: duration,
                isSeekable: isSeekable,
                demuxerStartTime: demuxerStartTime
            )

        case .tracksChanged(let sessionID, let tracks):
            guard sessionID == state.sessionID else { return [] }
            let previousSubCount = state.tracks.filter { $0.kind == .subtitle }.count
            state.tracks = tracks
            let newSubTracks = tracks.filter { $0.kind == .subtitle }
            // If an external subtitle track was just added, select it cleanly.
            if newSubTracks.count > previousSubCount,
               let newlyAddedExternal = newSubTracks.last(where: { $0.isExternal }) {
                return handleSelectSubtitleTrack(state: &state, trackID: newlyAddedExternal.id)
            }
            return []

        case .positionChanged(let sessionID, let position):
            guard sessionID == state.sessionID else { return [] }
            state.position = position

            switch state.replayState {
            case .seeking(let plan, let seekReq, let hasReply, let hasRestart, _, let pendingRestart):
                let withinTolerance = abs(position.microseconds - plan.start.microseconds) <= seekConfirmationTolerance.microseconds
                let confirmed = withinTolerance ? position : nil
                state.replayState = .seeking(
                    plan: plan,
                    seekRequestID: seekReq,
                    receivedCommandReply: hasReply,
                    receivedRestart: hasRestart,
                    confirmedPosition: confirmed,
                    pendingRestartRequested: pendingRestart
                )
                return tryConfirmReplaySeek(state: &state)

            case .replaying(let plan, _, _, _, _):
                return handleReplayBoundaryCheck(
                    state: &state,
                    sessionID: sessionID,
                    replayID: plan.id,
                    observedPosition: position
                )

            case .inactive, .recoveryPaused:
                return [.updateSpeechAnalysisPlayhead(
                    sessionID: sessionID,
                    trackRevision: state.trackRevision,
                    position: position,
                    isSeek: false
                )]
            }

        case .pauseStateChanged(let sessionID, let isPaused):
            guard sessionID == state.sessionID else { return [] }
            state.enginePaused = isPaused
            return []

        case .bufferingChanged(let sessionID, let isBuffering):
            guard sessionID == state.sessionID else { return [] }
            state.isBuffering = isBuffering
            return []

        case .seekCompleted(let sessionID):
            guard sessionID == state.sessionID else { return [] }
            if case .seeking(let plan, let seekReq, let hasReply, let hasRestart, let confirmedPos, let pendingRestart) = state.replayState {
                let nearStart = abs(state.position.microseconds - plan.start.microseconds) <= seekConfirmationTolerance.microseconds
                state.replayState = .seeking(
                    plan: plan,
                    seekRequestID: seekReq,
                    receivedCommandReply: hasReply,
                    receivedRestart: hasRestart,
                    confirmedPosition: confirmedPos ?? (nearStart ? state.position : nil),
                    pendingRestartRequested: pendingRestart
                )
                return tryConfirmReplaySeek(state: &state)
            }
            return []

        case .playbackRestart(let sessionID, let restartPosition):
            guard sessionID == state.sessionID else { return [] }
            if let restartPosition {
                state.position = restartPosition
            }
            if case .seeking(let plan, let seekReq, let hasReply, _, let prevConfirmed, let pendingRestart) = state.replayState {
                let pos = restartPosition ?? state.position
                let nearStart = abs(pos.microseconds - plan.start.microseconds) <= seekConfirmationTolerance.microseconds
                state.replayState = .seeking(
                    plan: plan,
                    seekRequestID: seekReq,
                    receivedCommandReply: hasReply,
                    receivedRestart: true,
                    confirmedPosition: nearStart ? pos : prevConfirmed,
                    pendingRestartRequested: pendingRestart
                )
                return tryConfirmReplaySeek(state: &state)
            }
            return []

        case .commandReply(let sessionID, let requestID, let succeeded, let errorMessage):
            guard sessionID == state.sessionID else { return [] }
            if case .seeking(let plan, let seekReq, _, let hasRestart, let confirmedPos, let pendingRestart) = state.replayState,
               seekReq == requestID {
                if !succeeded {
                    state.replayState = .recoveryPaused(
                        plan: plan,
                        reason: errorMessage ?? "Seek command failed."
                    )
                    let pauseReq = state.allocateRequestID()
                    return [
                        .cancelReplaySeekTimeout(sessionID: sessionID, replayID: plan.id),
                        .engineSetPaused(sessionID: sessionID, paused: true, requestID: pauseReq)
                    ]
                }
                state.replayState = .seeking(
                    plan: plan,
                    seekRequestID: seekReq,
                    receivedCommandReply: true,
                    receivedRestart: hasRestart,
                    confirmedPosition: confirmedPos,
                    pendingRestartRequested: pendingRestart
                )
                return tryConfirmReplaySeek(state: &state)
            }
            return []

        case .subtitleCueObserved(let sessionID, let rawStart, let rawEnd, let plainText):
            guard sessionID == state.sessionID,
                  state.userCaptionMode != .off,
                  let sub = state.selectedSubtitleTrack,
                  sub.isTimedTextTrack else {
                return []
            }
            let trimmed = plainText.trimmedWhitespace
            guard !trimmed.isEmpty else { return [] }

            // Spec Page 13: Apply user subtitle delay once to raw cue times.
            let adjustedStart = MediaTime(microseconds: Swift.max(0, rawStart.microseconds + state.manualSubtitleDelay.microseconds))
            let adjustedEnd = rawEnd.map { MediaTime(microseconds: Swift.max(adjustedStart.microseconds, $0.microseconds + state.manualSubtitleDelay.microseconds)) }

            let cue = SubtitleCue(
                start: adjustedStart,
                end: adjustedEnd,
                plainText: trimmed,
                trackRevision: state.trackRevision
            )
            recordObservedCue(state: &state, cue: cue)
            return []

        case .decoderStatsChanged(let sessionID, let activeDecoder, let droppedFrames):
            guard sessionID == state.sessionID else { return [] }
            let old = state.capabilities
            state.capabilities = EngineCapabilities(
                mpvClientAPIVersion: old.mpvClientAPIVersion,
                mpvVersion: old.mpvVersion,
                ffmpegSummary: old.ffmpegSummary,
                hasLibass: old.hasLibass,
                hasVideoToolbox: old.hasVideoToolbox,
                hasNeuralDenoiser: old.hasNeuralDenoiser,
                missingAudioFilters: old.missingAudioFilters,
                renderBackend: old.renderBackend,
                activeDecoder: activeDecoder,
                droppedFrames: droppedFrames
            )
            return []

        case .audioTrackDecodeFailed(let sessionID, _, _):
            guard sessionID == state.sessionID else { return [] }
            // Spec Page 4 exact copy: “This audio track can’t be decoded”
            state.audioStatus = .undecodable(message: "This audio track can’t be decoded")
            state.recoverableError = "This audio track can’t be decoded"
            return [.cancelSpeechAnalysis(sessionID: sessionID)]

        case .audioFilterRejected(let sessionID, _, _):
            guard sessionID == state.sessionID else { return [] }
            // Spec Page 11: A rejected graph falls back to Original.
            state.userProfile = .original
            state.appliedProfile = .original
            state.statusNotice = "Audio filter rejected; fell back to Original."
            return []

        case .renderBackendChanged(let backend, let warning):
            let old = state.capabilities
            state.capabilities = EngineCapabilities(
                mpvClientAPIVersion: old.mpvClientAPIVersion,
                mpvVersion: old.mpvVersion,
                ffmpegSummary: old.ffmpegSummary,
                hasLibass: old.hasLibass,
                hasVideoToolbox: old.hasVideoToolbox,
                hasNeuralDenoiser: old.hasNeuralDenoiser,
                missingAudioFilters: old.missingAudioFilters,
                renderBackend: backend,
                activeDecoder: old.activeDecoder,
                droppedFrames: old.droppedFrames
            )
            if let warning {
                state.recoverableError = warning
            }
            return []

        case .endOfFile(let sessionID):
            guard sessionID == state.sessionID else { return [] }
            state.reachedEOF = true
            state.playbackIntent = .paused
            // Spec Page 8: Clear overrides once, including on EOF.
            if let plan = state.replayState.activePlan {
                return clearReplayOverrides(state: &state, plan: plan)
            }
            return []

        case .fileLoadFailed(let sessionID, let filename, let reason):
            guard sessionID == state.sessionID else { return [] }
            var effects: [Effect] = [
                .cancelSpeechAnalysis(sessionID: sessionID),
                .releaseSessionLease(sessionID: sessionID)
            ]
            if let plan = state.replayState.activePlan {
                effects.append(.cancelReplaySeekTimeout(sessionID: sessionID, replayID: plan.id))
                effects.append(.stopReplayBoundaryMonitor(sessionID: sessionID, replayID: plan.id))
            }
            state.replayState = .inactive
            state.phase = .failed(filename: filename, reason: reason)
            state.recoverableError = "\(filename): \(reason)"
            return effects

        case .shutdown:
            state.replayState = .inactive
            state.phase = .idle
            return []
        }
    }

    private static func handleFileLoaded(
        state: inout PlayerState,
        tracks: [MediaTrack],
        duration: MediaTime,
        isSeekable: Bool,
        demuxerStartTime: MediaTime
    ) -> [Effect] {
        guard let media = state.media else { return [] }
        let session = state.sessionID

        state.phase = .ready
        state.tracks = tracks
        state.duration = duration
        state.isSeekable = isSeekable
        state.demuxerStartTime = demuxerStartTime
        state.trackRevision = state.trackRevision.next()

        var effects: [Effect] = []

        // Select audio track using stable track policy.
        let selectedAudio = TrackSelectionPolicy.selectAudioTrack(
            from: tracks,
            remembered: media.rememberedAudioTrack,
            preferredLanguages: state.preferences.preferredAudioLanguages
        )
        state.selectedAudioTrackID = selectedAudio?.id
        if let selectedAudio {
            effects.append(.engineSelectAudioTrack(sessionID: session, trackID: selectedAudio.id))
            state.audioStatus = .healthy
        } else {
            state.audioStatus = .silentOnly
        }

        // Select subtitle track using stable track policy.
        let selectedSubtitle = TrackSelectionPolicy.selectSubtitleTrack(
            from: tracks,
            audioLanguage: selectedAudio?.language,
            remembered: media.rememberedSubtitleTrack,
            preferredLanguages: state.preferences.preferredSubtitleLanguages
        )
        state.selectedSubtitleTrackID = selectedSubtitle?.id
        effects.append(.engineSelectSubtitleTrack(sessionID: session, trackID: selectedSubtitle?.id))

        let showCaptions = (state.userCaptionMode == .always && selectedSubtitle != nil)
        state.appliedSubtitlesVisible = showCaptions
        effects.append(.engineSetSubtitleVisibility(sessionID: session, visible: showCaptions))
        effects.append(.engineApplyCaptionAppearance(state.preferences.captionAppearance))

        // Apply user speed, volume, and listening profile before unpausing.
        let speedReq = state.allocateRequestID()
        state.appliedSpeed = state.userSpeed
        effects.append(.engineSetSpeed(sessionID: session, speed: state.userSpeed, requestID: speedReq))
        effects.append(.engineSetVolume(sessionID: session, volume: state.volume, muted: state.isMuted))

        let canApplyProfile = state.userProfile != .original &&
            state.capabilities.audioFiltersAvailable &&
            (!state.userProfile.requiresNeuralDenoiser || state.capabilities.neuralDenoiserAvailable)
        if canApplyProfile {
            let profileReq = state.allocateRequestID()
            state.appliedProfile = state.userProfile
            effects.append(.engineApplyListeningProfile(
                sessionID: session,
                profile: state.userProfile,
                useManualFade: false,
                requestID: profileReq
            ))
        }

        effects.append(.engineApplyVideoPreset(sessionID: session, preset: state.userVideoPreset))

        // Resume at saved position if valid and seekable.
        var initialPos = MediaTime.zero
        if isSeekable,
           let resumePos = media.resumePosition,
           resumePos > .zero,
           (duration == .zero || resumePos < duration) {
            initialPos = resumePos
            state.position = resumePos
            let seekReq = state.allocateRequestID()
            effects.append(.engineSeek(sessionID: session, target: resumePos, exact: true, replayID: nil, requestID: seekReq))
        }

        // Start read-only background speech analysis worker if audio track exists.
        if let selectedAudio {
            effects.append(.startSpeechAnalysis(
                sessionID: session,
                trackRevision: state.trackRevision,
                filePath: media.filePath,
                track: selectedAudio,
                demuxerStartTime: demuxerStartTime,
                initialPosition: initialPos
            ))
        }

        // Spec Page 6: "Start paused. Read tracks, duration and seekability after load, apply preferences, then play."
        let playReq = state.allocateRequestID()
        state.playbackIntent = .playing
        effects.append(.engineSetPaused(sessionID: session, paused: false, requestID: playReq))
        return effects
    }

    /// Confirms replay seek only when BOTH command reply AND playback restart + fresh position near `plan.start`
    /// have arrived (accepting reply and restart in EITHER order per Page 8).
    private static func tryConfirmReplaySeek(state: inout PlayerState) -> [Effect] {
        guard case .seeking(let plan, _, let hasReply, let hasRestart, let confirmedPos, let pendingRestart) = state.replayState else {
            return []
        }

        guard hasReply, hasRestart, confirmedPos != nil else {
            return []
        }

        let session = state.sessionID
        // If user pressed R again while the seek was still in flight, coalesce and restart cleanly now.
        if pendingRestart {
            let nextID = state.allocateReplayID()
            let coalescedPlan = ReplayPlan(
                id: nextID,
                sessionID: session,
                trackRevision: state.trackRevision,
                anchor: plan.anchor,
                start: plan.start,
                source: plan.source,
                requestedSpeed: plan.requestedSpeed,
                temporaryProfile: plan.temporaryProfile,
                revealCaptionsTemporarily: plan.revealCaptionsTemporarily,
                originPlayIntent: plan.originPlayIntent
            )
            var effects: [Effect] = [.cancelReplaySeekTimeout(sessionID: session, replayID: plan.id)]
            effects.append(contentsOf: beginReplaySeek(state: &state, plan: coalescedPlan, announce: false))
            return effects
        }

        state.replayState = .replaying(
            plan: plan,
            userChangedPlayIntent: false,
            userOverrodeProfile: false,
            userOverrodeSpeed: false,
            userOverrodeCaptionMode: false
        )

        let playReq = state.allocateRequestID()
        return [
            .cancelReplaySeekTimeout(sessionID: session, replayID: plan.id),
            .engineSetPaused(sessionID: session, paused: false, requestID: playReq),
            .startReplayBoundaryMonitor(sessionID: session, replayID: plan.id, anchor: plan.anchor)
        ]
    }

    private static func recordObservedCue(state: inout PlayerState, cue: SubtitleCue) {
        // Deduplicate / update active cue if same start and text, or replace open-ended cue when its end arrives.
        if let existingIdx = state.observedCues.lastIndex(where: {
            $0.trackRevision == cue.trackRevision &&
            $0.start == cue.start &&
            $0.plainText == cue.plainText
        }) {
            state.observedCues[existingIdx] = cue
        } else {
            state.observedCues.append(cue)
            state.observedCues.sort { $0.start < $1.start }
        }

        // Retain up to 60 seconds of observed cues relative to current position (Page 7).
        let cutoff = MediaTime(microseconds: Swift.max(0, state.position.microseconds - cueHistoryRetention.microseconds))
        state.observedCues.removeAll { existing in
            let reference = existing.end ?? existing.start
            return reference < cutoff
        }
    }

    private static func handlePersistenceTick(state: inout PlayerState, sessionID: SessionID) -> [Effect] {
        guard sessionID == state.sessionID,
              state.phase == .ready,
              let media = state.media else {
            return []
        }
        // Spec Page 13: "During replay save the anchor."
        let positionToSave = state.replayState.activePlan?.anchor ?? state.position
        return [
            .persistResumeProgress(
                sessionID: sessionID,
                fingerprint: media.fingerprint,
                position: positionToSave,
                duration: state.duration
            )
        ]
    }

    private static func computeTemporaryProfile(state: PlayerState) -> ListeningProfile {
        guard state.preferences.replayEnhancementEnabled,
              state.preferences.automaticReplayProfileSwitchingEnabled,
              state.capabilities.audioFiltersAvailable else {
            return state.userProfile
        }
        return state.userProfile == .original ? .dialogue : state.userProfile
    }
}

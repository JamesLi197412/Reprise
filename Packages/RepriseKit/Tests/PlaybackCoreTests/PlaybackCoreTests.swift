import Foundation
import Listening
import LocalStore
import PlaybackCore
import SpeechIndex
import XCTest

final class PlaybackCoreTests: XCTestCase {
    // MARK: - MediaTime

    func testMediaTimeMicrosecondPrecisionAndFormatting() {
        let t1 = MediaTime(seconds: 18 * 60 + 40.400)
        XCTAssertEqual(t1.microseconds, 1_120_400_000)
        XCTAssertEqual(t1.displayTimestamp, "18:40")
        XCTAssertEqual(t1.preciseTimestamp, "18:40.400")

        let t2 = MediaTime(seconds: 3600 + 32 * 60 + 14)
        XCTAssertEqual(t2.displayTimestamp, "1:32:14")
    }

    // MARK: - ReplayPlanner (Page 1 & Page 7 Exact Rules)

    func testPage1WorkedFilmExample() {
        let rev = TrackRevision(rawValue: 1)
        let subTrack = MediaTrack(id: 1, kind: .subtitle, language: "en", codec: "subrip")
        let anchor = MediaTime(milliseconds: (18 * 60 + 40) * 1000 + 400) // 18:40.400
        let cue = SubtitleCue(
            start: MediaTime(milliseconds: (18 * 60 + 36) * 1000 + 200), // 18:36.200
            end: MediaTime(milliseconds: (18 * 60 + 39) * 1000 + 800),   // 18:39.800
            plainText: "We still have time.",
            trackRevision: rev
        )

        let plan = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 1),
            sessionID: SessionID(rawValue: 1),
            trackRevision: rev,
            anchor: anchor,
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .onReplay,
            selectedSubtitleTrack: subTrack,
            originPlayIntent: .playing,
            observedCues: [cue],
            speechEvidence: .empty()
        ))

        XCTAssertNotNil(plan)
        // Start = B - 250 ms = 18:35.950; duration = 4.45 s; speed = 0.85x; profile temporarily Dialogue
        XCTAssertEqual(plan?.start, MediaTime(milliseconds: (18 * 60 + 35) * 1000 + 950))
        XCTAssertEqual(plan?.anchor, anchor)
        XCTAssertEqual(plan?.duration, MediaTime(milliseconds: 4_450))
        XCTAssertEqual(plan?.requestedSpeed, 0.85)
        XCTAssertEqual(plan?.temporaryProfile, .dialogue)
        XCTAssertEqual(plan?.revealCaptionsTemporarily, true)
        XCTAssertEqual(plan?.source, .textCaption)
        XCTAssertEqual(plan?.feedbackLabel, "Replaying · 0.85×")
    }

    func testReplayIgnoredWhenUnseekableOrBeforeHalfSecond() {
        let unseekable = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 1),
            sessionID: SessionID(rawValue: 1),
            trackRevision: .initial,
            anchor: MediaTime(seconds: 10),
            isSeekable: false,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .onReplay,
            selectedSubtitleTrack: nil,
            originPlayIntent: .playing,
            observedCues: [],
            speechEvidence: .empty()
        ))
        XCTAssertNil(unseekable)

        let tooEarly = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 2),
            sessionID: SessionID(rawValue: 1),
            trackRevision: .initial,
            anchor: MediaTime(milliseconds: 499),
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .onReplay,
            selectedSubtitleTrack: nil,
            originPlayIntent: .playing,
            observedCues: [],
            speechEvidence: .empty()
        ))
        XCTAssertNil(tooEarly)
    }

    func testCaptionTimingRulesAndOverlapMerging() {
        let rev = TrackRevision(rawValue: 2)
        let sub = MediaTrack(id: 1, kind: .subtitle, language: "en", codec: "subrip")

        // Case A: Active cue newer than 0.6s -> uses previous cue if ended within 2.0s
        let prevCue = SubtitleCue(start: MediaTime(seconds: 10.0), end: MediaTime(seconds: 12.0), plainText: "Prev", trackRevision: rev)
        let newActive = SubtitleCue(start: MediaTime(seconds: 13.5), end: MediaTime(seconds: 16.0), plainText: "New", trackRevision: rev)
        let anchorA = MediaTime(seconds: 13.9) // Active only 0.4s (< 0.6s); prev ended 1.9s ago (<= 2.0s)

        let planA = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 1),
            sessionID: SessionID(rawValue: 1),
            trackRevision: rev,
            anchor: anchorA,
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .always,
            selectedSubtitleTrack: sub,
            originPlayIntent: .playing,
            observedCues: [prevCue, newActive],
            speechEvidence: .empty()
        ))
        XCTAssertEqual(planA?.source, .textCaption)
        XCTAssertEqual(planA?.start, MediaTime(milliseconds: 9_750)) // 10.0s - 250ms

        // Case B: Active cue >= 0.6s -> uses active cue
        let anchorB = MediaTime(seconds: 14.2) // Active 0.7s >= 0.6s
        let planB = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 2),
            sessionID: SessionID(rawValue: 1),
            trackRevision: rev,
            anchor: anchorB,
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .always,
            selectedSubtitleTrack: sub,
            originPlayIntent: .playing,
            observedCues: [prevCue, newActive],
            speechEvidence: .empty()
        ))
        XCTAssertEqual(planB?.source, .textCaption)
        XCTAssertEqual(planB?.start, MediaTime(milliseconds: 13_250)) // 13.5s - 250ms

        // Case C: Overlapping cues combine into one interval
        let c1 = SubtitleCue(start: MediaTime(seconds: 20.0), end: MediaTime(seconds: 22.0), plainText: "Speaker 1", trackRevision: rev)
        let c2 = SubtitleCue(start: MediaTime(seconds: 21.5), end: MediaTime(seconds: 24.0), plainText: "Speaker 2", trackRevision: rev)
        let planC = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 3),
            sessionID: SessionID(rawValue: 1),
            trackRevision: rev,
            anchor: MediaTime(seconds: 24.5),
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .always,
            selectedSubtitleTrack: sub,
            originPlayIntent: .playing,
            observedCues: [c1, c2],
            speechEvidence: .empty()
        ))
        XCTAssertEqual(planC?.source, .textCaption)
        XCTAssertEqual(planC?.start, MediaTime(milliseconds: 19_750)) // Merged interval begins at 20.0s - 250ms

        // Case D: Captions Off NEVER uses cue text (falls back to timed rewind when no speech)
        let planOff = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 4),
            sessionID: SessionID(rawValue: 1),
            trackRevision: rev,
            anchor: MediaTime(seconds: 24.5),
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .off,
            selectedSubtitleTrack: sub,
            originPlayIntent: .playing,
            observedCues: [c1, c2],
            speechEvidence: .empty()
        ))
        XCTAssertEqual(planOff?.source, .timedRewind(duration: MediaTime(seconds: 8.0)))
        XCTAssertEqual(planOff?.revealCaptionsTemporarily, false)
        XCTAssertEqual(planOff?.feedbackLabel, "Last 8 seconds")
    }

    func testSpeechOpenSpanCapAndDelayInvalidation() {
        let session = SessionID(rawValue: 1)
        let rev = TrackRevision(rawValue: 3)
        let anchor = MediaTime(seconds: 30.0)

        // Open speech span starting 15s ago -> clipped at A and capped at A - 12s (18.0s)
        let openSpan = SpeechSpan(start: MediaTime(seconds: 15.0), end: nil, trackRevision: rev, isConfirmed: true)
        let evidence = SpeechEvidenceSnapshot(
            sessionID: session,
            trackRevision: rev,
            coveredStart: MediaTime(seconds: 10.0),
            coveredEnd: anchor,
            isValid: true,
            spans: [openSpan]
        )

        let planSpeech = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 1),
            sessionID: session,
            trackRevision: rev,
            anchor: anchor,
            isSeekable: true,
            userSpeed: 0.75, // Already slower than 0.85x -> preserve 0.75x!
            userProfile: .night,
            captionMode: .off,
            selectedSubtitleTrack: nil,
            originPlayIntent: .playing,
            observedCues: [],
            speechEvidence: evidence
        ))

        XCTAssertEqual(planSpeech?.source, .recentSpeech)
        XCTAssertEqual(planSpeech?.start, MediaTime(seconds: 18.0)) // 12-second cap enforced!
        XCTAssertEqual(planSpeech?.anchor, anchor)
        XCTAssertEqual(planSpeech?.requestedSpeed, 0.75) // Preserved slower speed!
        XCTAssertEqual(planSpeech?.temporaryProfile, .night) // Kept Night!

        // Nonzero manual audio delay invalidates speech evidence -> falls back to 8s timed rewind!
        let planDelayed = ReplayPlanner.makePlan(for: .init(
            replayID: ReplayID(rawValue: 2),
            sessionID: session,
            trackRevision: rev,
            anchor: anchor,
            isSeekable: true,
            userSpeed: 1.0,
            userProfile: .original,
            captionMode: .off,
            selectedSubtitleTrack: nil,
            originPlayIntent: .playing,
            observedCues: [],
            speechEvidence: evidence,
            manualAudioDelay: MediaTime(milliseconds: 250)
        ))
        XCTAssertEqual(planDelayed?.source, .timedRewind(duration: MediaTime(seconds: 8.0)))
    }

    // MARK: - PlaybackReducer State Machine & Race Guards (Page 8)

    func testReplayConfirmationBothReplyAndRestartOrdersAndCleanExit() {
        for replyFirst in [true, false] {
            var state = makeLoadedState(position: MediaTime(seconds: 20.0), paused: false)
            let session = state.sessionID

            // Press R -> seeking
            let effects = PlaybackReducer.reduce(state: &state, event: .intent(.replayLine(isKeyRepeat: false)))
            guard case .seeking(let plan, let seekReq?, _, _, _, _) = state.replayState else {
                return XCTFail("Expected seeking state")
            }
            XCTAssertEqual(plan.anchor, MediaTime(seconds: 20.0))
            XCTAssertEqual(plan.start, MediaTime(seconds: 12.0)) // 8s timed rewind
            XCTAssertEqual(state.appliedSpeed, 0.85)
            XCTAssertEqual(state.appliedProfile, .dialogue)
            XCTAssertEqual(state.userSpeed, 1.0) // User choice untouched!
            XCTAssertEqual(state.userProfile, .original)
            XCTAssertTrue(effects.contains { if case .scheduleReplaySeekTimeout = $0 { return true }; return false })

            // Deliver command reply and playback restart in either order
            if replyFirst {
                let e1 = PlaybackReducer.reduce(state: &state, event: .engine(.commandReply(
                    sessionID: session, requestID: seekReq, succeeded: true, errorMessage: nil
                )))
                XCTAssertTrue(e1.isEmpty) // Waiting for restart + position!
                XCTAssertTrue(state.replayState.isSeeking)

                let e2 = PlaybackReducer.reduce(state: &state, event: .engine(.playbackRestart(
                    sessionID: session, position: plan.start + MediaTime(milliseconds: 40)
                )))
                XCTAssertTrue(state.replayState.isReplaying)
                XCTAssertTrue(e2.contains { if case .startReplayBoundaryMonitor = $0 { return true }; return false })
            } else {
                let e1 = PlaybackReducer.reduce(state: &state, event: .engine(.playbackRestart(
                    sessionID: session, position: plan.start + MediaTime(milliseconds: 40)
                )))
                XCTAssertTrue(e1.isEmpty) // Waiting for command reply!
                XCTAssertTrue(state.replayState.isSeeking)

                let e2 = PlaybackReducer.reduce(state: &state, event: .engine(.commandReply(
                    sessionID: session, requestID: seekReq, succeeded: true, errorMessage: nil
                )))
                XCTAssertTrue(state.replayState.isReplaying)
                XCTAssertTrue(e2.contains { if case .startReplayBoundaryMonitor = $0 { return true }; return false })
            }

            // Reach anchor A -> removes overrides WITHOUT issuing a second seek!
            let exitEffects = PlaybackReducer.reduce(state: &state, event: .replayBoundaryCheck(
                sessionID: session,
                replayID: plan.id,
                observedPosition: plan.anchor + MediaTime(milliseconds: 12)
            ))
            XCTAssertEqual(state.replayState, .inactive)
            XCTAssertEqual(state.appliedSpeed, 1.0)
            XCTAssertEqual(state.appliedProfile, .original)
            XCTAssertFalse(exitEffects.contains { if case .engineSeek = $0 { return true }; return false })
        }
    }

    func testPausedOriginAndDeliberateResumeDuringReplay() {
        // Case 1: Paused origin without resume -> pauses again at A
        var s1 = makeLoadedState(position: MediaTime(seconds: 20.0), paused: true)
        _ = PlaybackReducer.reduce(state: &s1, event: .intent(.replayLine(isKeyRepeat: false)))
        confirmActiveSeek(state: &s1)
        let plan1 = s1.replayState.activePlan!
        let exit1 = PlaybackReducer.reduce(state: &s1, event: .replayBoundaryCheck(
            sessionID: s1.sessionID, replayID: plan1.id, observedPosition: plan1.anchor
        ))
        XCTAssertTrue(exit1.contains {
            if case .engineSetPaused(_, let paused, _) = $0 { return paused }
            return false
        })

        // Case 2: Paused origin + deliberate play/resume -> keeps playing past A!
        var s2 = makeLoadedState(position: MediaTime(seconds: 20.0), paused: true)
        _ = PlaybackReducer.reduce(state: &s2, event: .intent(.replayLine(isKeyRepeat: false)))
        confirmActiveSeek(state: &s2)
        _ = PlaybackReducer.reduce(state: &s2, event: .intent(.pause))
        _ = PlaybackReducer.reduce(state: &s2, event: .intent(.play))
        let plan2 = s2.replayState.activePlan!
        let exit2 = PlaybackReducer.reduce(state: &s2, event: .replayBoundaryCheck(
            sessionID: s2.sessionID, replayID: plan2.id, observedPosition: plan2.anchor
        ))
        XCTAssertFalse(exit2.contains {
            if case .engineSetPaused(_, let paused, _) = $0 { return paused }
            return false
        })
    }

    func testExplicitUserChangesDuringReplayOverrideTemporaries() {
        var state = makeLoadedState(position: MediaTime(seconds: 25.0), paused: false)
        _ = PlaybackReducer.reduce(state: &state, event: .intent(.replayLine(isKeyRepeat: false)))
        confirmActiveSeek(state: &state)
        let plan = state.replayState.activePlan!

        // User explicitly switches profile to Night and speed to 1.25x during replay
        _ = PlaybackReducer.reduce(state: &state, event: .intent(.setListeningProfile(.night)))
        _ = PlaybackReducer.reduce(state: &state, event: .intent(.setSpeed(1.25)))
        XCTAssertEqual(state.effectiveProfile, .night)
        XCTAssertEqual(state.effectiveSpeed, 1.25)

        // When replay reaches anchor A, user's explicit choices stay intact!
        _ = PlaybackReducer.reduce(state: &state, event: .replayBoundaryCheck(
            sessionID: state.sessionID, replayID: plan.id, observedPosition: plan.anchor
        ))
        XCTAssertEqual(state.replayState, .inactive)
        XCTAssertEqual(state.userProfile, .night)
        XCTAssertEqual(state.appliedProfile, .night)
        XCTAssertEqual(state.userSpeed, 1.25)
        XCTAssertEqual(state.appliedSpeed, 1.25)
    }

    func testTwoSecondSeekTimeoutRecoveryAndReturn() {
        var state = makeLoadedState(position: MediaTime(seconds: 20.0), paused: false)
        _ = PlaybackReducer.reduce(state: &state, event: .intent(.replayLine(isKeyRepeat: false)))
        let plan = state.replayState.activePlan!

        let timeoutEffects = PlaybackReducer.reduce(
            state: &state,
            event: .replaySeekTimedOut(sessionID: state.sessionID, replayID: plan.id)
        )
        XCTAssertTrue(state.replayState.isRecoveryPaused)
        XCTAssertTrue(timeoutEffects.contains {
            if case .engineSetPaused(_, true, _) = $0 { return true }
            return false
        })

        // Return action restores overrides and seeks cleanly back to anchor A
        let returnEffects = PlaybackReducer.reduce(state: &state, event: .intent(.returnFromReplayRecovery))
        XCTAssertEqual(state.replayState, .inactive)
        XCTAssertEqual(state.appliedProfile, .original)
        XCTAssertEqual(state.appliedSpeed, 1.0)
        XCTAssertTrue(returnEffects.contains {
            if case .engineSeek(_, let target, true, nil, _) = $0 { return target == plan.anchor }
            return false
        })
    }

    /// Page 15 verification target:
    /// "Randomize R, R again, Escape, pause, scrub, close and track changes during seeks.
    /// Zero stale overrides across 200 sequences. Recovery never reopens an old file."
    func testRandomized250SequenceStressZeroStaleOverrides() {
        var rng = SeededGenerator(seed: 0x5245_5052_4953_4501)

        for seq in 0..<250 {
            var state = makeLoadedState(position: MediaTime(seconds: 30.0), paused: (seq % 2 == 0))
            let initialSession = state.sessionID

            let stepCount = 8 + Int(rng.next() % 12)
            for _ in 0..<stepCount {
                let op = rng.next() % 13
                var emitted: [Effect] = []

                switch op {
                case 0: // R
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.replayLine(isKeyRepeat: false)))
                case 1: // R auto-repeat (must be ignored)
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.replayLine(isKeyRepeat: true)))
                    XCTAssertTrue(emitted.isEmpty)
                case 2: // Escape
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.cancelReplay))
                case 3: // Space
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.togglePlayPause))
                case 4: // Scrub
                    let t = MediaTime(seconds: Double(5 + (rng.next() % 50)))
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.seekAbsolute(target: t)))
                case 5: // Track switch
                    let tid = (rng.next() % 2 == 0) ? 1 : 2
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.selectAudioTrack(id: tid)))
                case 6: // Profile / Compare
                    emitted = PlaybackReducer.reduce(state: &state, event: .intent(.compareSound))
                case 7: // Confirm seek if seeking
                    if case .seeking(let plan, let req?, _, _, _, _) = state.replayState {
                        _ = PlaybackReducer.reduce(state: &state, event: .engine(.commandReply(
                            sessionID: state.sessionID, requestID: req, succeeded: true, errorMessage: nil
                        )))
                        emitted = PlaybackReducer.reduce(state: &state, event: .engine(.playbackRestart(
                            sessionID: state.sessionID, position: plan.start
                        )))
                    }
                case 8: // Seek timeout
                    if let plan = state.replayState.activePlan {
                        emitted = PlaybackReducer.reduce(state: &state, event: .replaySeekTimedOut(
                            sessionID: state.sessionID, replayID: plan.id
                        ))
                    }
                case 9: // Recovery retry or return
                    if state.replayState.isRecoveryPaused {
                        if rng.next() % 2 == 0 {
                            emitted = PlaybackReducer.reduce(state: &state, event: .intent(.retryReplaySeek))
                        } else {
                            emitted = PlaybackReducer.reduce(state: &state, event: .intent(.returnFromReplayRecovery))
                        }
                    }
                case 10: // Reach anchor A
                    if case .replaying(let plan, _, _, _, _) = state.replayState {
                        emitted = PlaybackReducer.reduce(state: &state, event: .replayBoundaryCheck(
                            sessionID: state.sessionID, replayID: plan.id, observedPosition: plan.anchor
                        ))
                    }
                case 11: // EOF
                    emitted = PlaybackReducer.reduce(state: &state, event: .engine(.endOfFile(sessionID: state.sessionID)))
                default: // Stale late reply from previous session must be ignored!
                    let staleSession = SessionID(rawValue: initialSession.rawValue + 999)
                    emitted = PlaybackReducer.reduce(state: &state, event: .engine(.playbackRestart(
                        sessionID: staleSession, position: MediaTime(seconds: 1.0)
                    )))
                    XCTAssertTrue(emitted.isEmpty)
                }

                // Invariant: Never emit a seek targeting a different sessionID!
                for effect in emitted {
                    if case .engineSeek(let effSession, _, _, _, _) = effect {
                        XCTAssertEqual(effSession, state.sessionID)
                    }
                }
            }

            // Force termination (Esc / Close) and verify ZERO stale overrides!
            if state.replayState.isActive {
                _ = PlaybackReducer.reduce(state: &state, event: .intent(.cancelReplay))
            }
            XCTAssertEqual(state.replayState, .inactive)
            XCTAssertEqual(state.appliedSpeed, state.userSpeed)
            XCTAssertEqual(state.appliedProfile, state.userProfile)
            let expectedVis = (state.userCaptionMode == .always && state.selectedSubtitleTrack != nil)
            XCTAssertEqual(state.appliedSubtitlesVisible, expectedVis)

            // Now open a brand-new file and confirm stale timeout/recovery from old session does nothing!
            let oldSession = state.sessionID
            _ = PlaybackReducer.reduce(state: &state, event: .intent(.open(
                filePath: "/tmp/second_\(seq).mkv",
                filename: "second_\(seq).mkv",
                fingerprint: nil,
                resumePosition: nil,
                rememberedAudioTrack: nil,
                rememberedSubtitleTrack: nil
            )))
            let staleEffects = PlaybackReducer.reduce(state: &state, event: .replaySeekTimedOut(
                sessionID: oldSession, replayID: ReplayID(rawValue: 1)
            ))
            XCTAssertTrue(staleEffects.isEmpty)
            XCTAssertNotEqual(state.sessionID, oldSession)
        }
    }

    // MARK: - Track Selection Policy (Pages 4 & 13)

    func testTrackSelectionPolicyAvoidsCommentaryAndHandlesAmbiguity() {
        let commentary = MediaTrack(id: 1, kind: .audio, language: "en", title: "Director Commentary", codec: "aac", channelCount: 2, isDefault: true, isCommentary: true)
        let mainEn = MediaTrack(id: 2, kind: .audio, language: "en", title: "Main", codec: "ac3", channelCount: 6, isDefault: false)
        let mainDe = MediaTrack(id: 3, kind: .audio, language: "de", title: "Deutsch", codec: "aac", channelCount: 2, isDefault: false)

        let picked = TrackSelectionPolicy.selectAudioTrack(
            from: [commentary, mainEn, mainDe],
            remembered: nil,
            preferredLanguages: ["en"]
        )
        XCTAssertEqual(picked?.id, 2) // Avoided commentary even though commentary was marked default!

        // Ambiguous remembered match falls back to file default
        let dup1 = MediaTrack(id: 10, kind: .audio, language: "de", codec: "aac", channelCount: 2, isDefault: false)
        let dup2 = MediaTrack(id: 11, kind: .audio, language: "de", codec: "aac", channelCount: 2, isDefault: true)
        let rememberedAmbiguous = StableTrackDescriptor(kind: .audio, language: "de", codec: "aac", channelCount: 2)
        let pickedAmbig = TrackSelectionPolicy.selectAudioTrack(
            from: [dup1, dup2],
            remembered: rememberedAmbiguous,
            preferredLanguages: ["en"]
        )
        XCTAssertEqual(pickedAmbig?.id, 11) // File default!

        // Subtitle selection does NOT silently substitute an unrelated language
        let frenchSub = MediaTrack(id: 20, kind: .subtitle, language: "fr", codec: "subrip", isDefault: true)
        let pickedSub = TrackSelectionPolicy.selectSubtitleTrack(
            from: [frenchSub],
            audioLanguage: "en",
            remembered: nil,
            preferredLanguages: ["en", "de"]
        )
        XCTAssertNil(pickedSub)
    }

    // MARK: - Listening DSP Specification (Pages 9 & 11)

    func testListeningFilterGraphMatchesPage11Exactly() {
        XCTAssertNil(ListeningGraphBuilder.ffmpegFilterGraph(for: ListeningProfile.original))

        let expectedDialogue =
            "aformat=sample_fmts=fltp:channel_layouts=stereo," +
            "highpass=f=75:p=2," +
            "equalizer=f=2300:t=q:w=0.9:g=2," +
            "acompressor=threshold=0.10000:ratio=1.8:attack=12:release=190:makeup=1.18850:knee=2.828:link=maximum:detection=rms," +
            "alimiter=limit=0.79433:attack=5:release=80:level=0:latency=1"

        let expectedNight =
            "aformat=sample_fmts=fltp:channel_layouts=stereo," +
            "highpass=f=70:p=2," +
            "equalizer=f=2300:t=q:w=0.9:g=1.5," +
            "acompressor=threshold=0.05012:ratio=3.2:attack=8:release=320:makeup=1.58489:knee=2.828:link=maximum:detection=rms," +
            "alimiter=limit=0.63096:attack=5:release=80:level=0:latency=1"

        XCTAssertEqual(ListeningGraphBuilder.ffmpegFilterGraph(for: ListeningProfile.dialogue), expectedDialogue)
        XCTAssertEqual(ListeningGraphBuilder.ffmpegFilterGraph(for: ListeningProfile.night), expectedNight)

        let policy = MPVAudioPolicy.makePolicy(for: .dialogue, useManualFade: true)
        XCTAssertEqual(policy.mpvRemoveCommand, ["af", "remove", "@reprise-listening"])
        XCTAssertEqual(policy.mpvAddCommand, ["af", "add", "@reprise-listening:lavfi=[\(expectedDialogue)]"])
    }

    func testVoiceIsolationPolicyVideoPresetsAndCapabilityGating() {
        // Bundled BSD-3-Clause RNNoise model must resolve from Listening's Bundle.module
        let modelPath = ListeningGraphBuilder.bundledRNNoiseModelPath
        XCTAssertNotNil(modelPath, "Expected bundled reprise_rnnoise.rnnn inside Listening module resources")

        let graph = ListeningGraphBuilder.ffmpegFilterGraph(for: .voiceIsolation)
        XCTAssertNotNil(graph)
        XCTAssertTrue(graph?.contains("aresample=48000") == true)
        XCTAssertTrue(graph?.contains("arnndn=m=") == true)
        XCTAssertTrue(graph?.contains("highpass=f=80:p=2") == true)

        let crisp = MPVVideoPolicy.makePolicy(for: .crisp)
        XCTAssertTrue(crisp.debandEnabled)
        XCTAssertGreaterThan(crisp.sharpen, 0)
        XCTAssertEqual(crisp.lumaScaler, "ewa_lanczossharp")

        let cinema = MPVVideoPolicy.makePolicy(for: .cinema)
        XCTAssertTrue(cinema.debandEnabled)
        XCTAssertGreaterThan(cinema.contrast, 0)
        XCTAssertGreaterThan(cinema.saturation, 0)

        let orig = MPVVideoPolicy.makePolicy(for: .original)
        XCTAssertFalse(orig.debandEnabled)
        XCTAssertEqual(orig.sharpen, 0)

        // Reducer capability gating: rejects Voice Isolation cleanly if neural denoiser is unavailable
        var state = makeLoadedState(position: MediaTime(seconds: 10), paused: false)
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.capabilitiesDetected(
            EngineCapabilities(hasNeuralDenoiser: false)
        )))
        let blockedEffects = PlaybackReducer.reduce(state: &state, event: .intent(.setListeningProfile(.voiceIsolation)))
        XCTAssertTrue(blockedEffects.isEmpty)
        XCTAssertEqual(state.userProfile, .original)

        // When neural denoiser IS available, switching to Voice Isolation & GPU Video Preset emits engine effects
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.capabilitiesDetected(
            EngineCapabilities(hasNeuralDenoiser: true)
        )))
        let voiceEffects = PlaybackReducer.reduce(state: &state, event: .intent(.setListeningProfile(.voiceIsolation)))
        XCTAssertEqual(state.userProfile, .voiceIsolation)
        XCTAssertTrue(voiceEffects.contains {
            if case .engineApplyListeningProfile(_, .voiceIsolation, true, _) = $0 { return true }
            return false
        })

        let videoEffects = PlaybackReducer.reduce(state: &state, event: .intent(.setVideoPreset(.cinema)))
        XCTAssertEqual(state.userVideoPreset, .cinema)
        XCTAssertTrue(videoEffects.contains {
            if case .engineApplyVideoPreset(_, .cinema) = $0 { return true }
            return false
        })
    }

    // MARK: - SpeechSegmenter (Page 12 Rules)

    func testSpeechSegmenterBackdatingSilenceCloseMergeAndDiscard() {
        var seg = SpeechSegmenter(sessionID: SessionID(rawValue: 1), trackRevision: TrackRevision(rawValue: 1))

        // 0..100ms silence (5 frames)
        for i in 0..<5 {
            seg.ingest(pts: MediaTime(milliseconds: Int64(i * 20)), isVoiced: false, rmsLevel: 0.01)
        }
        // Onset pattern: V(100), U(120), V(140), V(160) -> 3 of 5 voiced! Backdates to 100ms!
        seg.ingest(pts: MediaTime(milliseconds: 100), isVoiced: true, rmsLevel: 0.5)
        seg.ingest(pts: MediaTime(milliseconds: 120), isVoiced: false, rmsLevel: 0.1)
        seg.ingest(pts: MediaTime(milliseconds: 140), isVoiced: true, rmsLevel: 0.6)
        seg.ingest(pts: MediaTime(milliseconds: 160), isVoiced: true, rmsLevel: 0.6)

        // Confirmed open span published immediately while speech continues!
        let openSnap = seg.snapshot()
        XCTAssertEqual(openSnap.spans.count, 1)
        XCTAssertEqual(openSnap.spans[0].start, MediaTime(milliseconds: 100))
        XCTAssertNil(openSnap.spans[0].end)

        // Continue speech up to 500ms
        for ms in stride(from: 180, to: 500, by: 20) {
            seg.ingest(pts: MediaTime(milliseconds: Int64(ms)), isVoiced: true, rmsLevel: 0.55)
        }
        // 300ms silence (15 frames: 500..780ms) closes the span at 500ms (last voiced end)
        for ms in stride(from: 500, to: 800, by: 20) {
            seg.ingest(pts: MediaTime(milliseconds: Int64(ms)), isVoiced: false, rmsLevel: 0.01)
        }
        let closedSnap = seg.snapshot()
        XCTAssertEqual(closedSnap.spans.count, 1)
        XCTAssertEqual(closedSnap.spans[0].start, MediaTime(milliseconds: 100))
        XCTAssertEqual(closedSnap.spans[0].end, MediaTime(milliseconds: 500))

        // Short burst starting at 820ms (gap 320ms <= 350ms!) merges with previous span!
        for ms in stride(from: 820, to: 1120, by: 20) {
            seg.ingest(pts: MediaTime(milliseconds: Int64(ms)), isVoiced: true, rmsLevel: 0.6)
        }
        for ms in stride(from: 1120, to: 1600, by: 20) {
            seg.ingest(pts: MediaTime(milliseconds: Int64(ms)), isVoiced: false, rmsLevel: 0.01)
        }
        let mergedSnap = seg.snapshot()
        XCTAssertEqual(mergedSnap.spans.count, 1)
        XCTAssertEqual(mergedSnap.spans[0].start, MediaTime(milliseconds: 100))
        XCTAssertEqual(mergedSnap.spans[0].end, MediaTime(milliseconds: 1120))

        // Tiny isolated burst < 240ms (1600..1720 = 120ms) after > 350ms gap is discarded!
        for ms in stride(from: 1600, to: 1720, by: 20) {
            seg.ingest(pts: MediaTime(milliseconds: Int64(ms)), isVoiced: true, rmsLevel: 0.4)
        }
        for ms in stride(from: 1720, to: 2100, by: 20) {
            seg.ingest(pts: MediaTime(milliseconds: Int64(ms)), isVoiced: false, rmsLevel: 0.01)
        }
        XCTAssertEqual(seg.snapshot().spans.count, 1) // Short 120ms blip discarded!
    }

    // MARK: - LocalStore (Page 13 & 17)

    func testLocalStoreEdgeSkipPrivateSessionClearHistoryAndRedaction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reprise-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MediaHistoryStore(baseDirectory: tempDir, privateSessionEnabled: false)
        let fp = MediaFingerprint(rawValue: "abc123")

        await store.recordOpen(fingerprint: fp, displayName: "Film.mkv", bookmarkData: nil, fallbackPath: "/tmp/Film.mkv")

        // Within first 15s -> skipped
        await store.saveProgress(fingerprint: fp, position: MediaTime(seconds: 10), duration: MediaTime(seconds: 120))
        let recStart = await store.record(for: fp)
        XCTAssertNil(recStart?.lastPosition)

        // Middle -> saved
        await store.saveProgress(fingerprint: fp, position: MediaTime(seconds: 45), duration: MediaTime(seconds: 120))
        let recMid = await store.record(for: fp)
        XCTAssertEqual(recMid?.lastPosition, MediaTime(seconds: 45))

        // Within last 15s -> skipped
        await store.saveProgress(fingerprint: fp, position: MediaTime(seconds: 110), duration: MediaTime(seconds: 120))
        let recEnd = await store.record(for: fp)
        XCTAssertNil(recEnd?.lastPosition)

        // Private Session hides and blocks writes
        await store.setPrivateSession(true)
        let privateItems = await store.recentItems()
        XCTAssertTrue(privateItems.isEmpty)
        await store.recordOpen(fingerprint: MediaFingerprint(rawValue: "secret"), displayName: "Secret.mkv", bookmarkData: nil, fallbackPath: nil)
        await store.setPrivateSession(false)
        let secretRec = await store.record(for: MediaFingerprint(rawValue: "secret"))
        XCTAssertNil(secretRec)

        // Clear History removes records while active lease stays intact
        let leases = SecurityScopedLeaseManager()
        let activeSession = SessionID(rawValue: 7)
        leases.acquire(url: tempDir, for: activeSession)
        await store.clearHistory()
        let clearedItems = await store.recentItems()
        XCTAssertTrue(clearedItems.isEmpty)
        XCTAssertEqual(leases.activeLeaseCount, 1)
        leases.release(sessionID: activeSession)
        XCTAssertEqual(leases.activeLeaseCount, 0)

        // Diagnostic redactor strips paths and captions
        let rawLog = "Opened /Users/jamesli/Movies/PrivateFilm.mkv with sub-text=\"We still have time.\""
        let redacted = DiagnosticRedactor.redact(rawLog)
        XCTAssertFalse(redacted.contains("jamesli"))
        XCTAssertFalse(redacted.contains("PrivateFilm"))
        XCTAssertFalse(redacted.contains("We still have time"))
    }

    func testSRTSubtitleFormatterWrappingTimingAndSerialization() {
        let segments: [TimedTranscriptSegment] = [
            .init(start: MediaTime(milliseconds: 1_000), end: MediaTime(milliseconds: 1_400), text: "We"),
            .init(start: MediaTime(milliseconds: 1_420), end: MediaTime(milliseconds: 1_800), text: "still"),
            .init(start: MediaTime(milliseconds: 1_820), end: MediaTime(milliseconds: 2_100), text: "have"),
            .init(start: MediaTime(milliseconds: 2_120), end: MediaTime(milliseconds: 2_600), text: "time."),
            // Sentence boundary + 1.2s pause -> starts cue 2
            .init(start: MediaTime(milliseconds: 3_800), end: MediaTime(milliseconds: 4_500), text: "Look"),
            .init(start: MediaTime(milliseconds: 4_520), end: MediaTime(milliseconds: 5_200), text: "at the ridge before the weather turns completely dark tonight.")
        ]

        let cues = SRTSubtitleFormatter.buildCues(from: segments)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].index, 1)
        XCTAssertEqual(cues[0].start, MediaTime(milliseconds: 1_000))
        XCTAssertEqual(cues[0].end, MediaTime(milliseconds: 2_600))
        XCTAssertEqual(cues[0].text, "We still have time.")

        // Long cue wraps cleanly onto 2 lines
        XCTAssertTrue(cues[1].text.contains("\n"))
        XCTAssertLessThanOrEqual(cues[0].end, cues[1].start)

        let srt = SRTSubtitleFormatter.renderSRT(cues: cues)
        XCTAssertTrue(srt.contains("00:00:01,000 --> 00:00:02,600"))
        XCTAssertTrue(srt.contains("We still have time."))
    }

    func testVideoSummarizerTranscriptParsingChunkingMomentsAndRedactionFilterGraphs() {
        let sampleSRT = """
        1
        00:00:02,000 --> 00:00:05,500
        <i>We still have time</i> before sunrise.

        2
        00:01:14,200 --> 00:01:18,000
        {\\an8}Look at the mountain ridge across the valley.
        """
        let parsed = SubtitleTranscriptLoader.parseSRTOrVTT(sampleSRT)
        XCTAssertTrue(parsed.contains("[00:02] We still have time before sunrise."))
        XCTAssertTrue(parsed.contains("[01:14] Look at the mountain ridge across the valley."))
        XCTAssertFalse(parsed.contains("<i>"))
        XCTAssertFalse(parsed.contains("\\an8"))

        // Chunking splits cleanly along line boundaries
        let longTranscript = (0..<120).map { "[\(String(format: "%02d:%02d", $0 / 60, $0 % 60))] Dialogue line number \($0) with enough words to chunk." }.joined(separator: "\n")
        let chunks = VideoSummarizer.chunkTranscript(longTranscript, maxCharactersPerChunk: 800)
        XCTAssertGreaterThan(chunks.count, 5)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, 800)
        }

        // Clickable timestamped moment extraction from Markdown summary
        let md = """
        ## Notable Moments
        - [00:02] **Opening plan** before sunrise
        - [01:14] Crossing the mountain ridge
        - [1:02:05] Final arrival at the station
        """
        let moments = VideoSummarizer.extractMoments(fromMarkdown: md)
        XCTAssertEqual(moments.count, 3)
        XCTAssertEqual(moments[0].time, MediaTime(seconds: 2))
        XCTAssertEqual(moments[1].time, MediaTime(seconds: 74))
        XCTAssertEqual(moments[2].time, MediaTime(seconds: 3725))

        // API key redaction in DiagnosticRedactor
        let leaked = "OpenAI sk-proj-1234567890abcdef1234567890 and Claude sk-ant-api03-abcdef1234567890 and Gemini AIzaSyD1234567890abcdefghijk"
        let redacted = DiagnosticRedactor.redact(leaked)
        XCTAssertFalse(redacted.contains("sk-proj-"))
        XCTAssertFalse(redacted.contains("sk-ant-"))
        XCTAssertFalse(redacted.contains("AIzaSy"))

        // Video & audio redaction FFmpeg filter graph construction
        let boxes: [VisualRedactionBox] = [
            VisualRedactionBox(x: 0.1, y: 0.1, width: 0.25, height: 0.2, style: .blur),
            VisualRedactionBox(x: 0.5, y: 0.5, width: 0.2, height: 0.2, style: .pixelate),
            VisualRedactionBox(x: 0.75, y: 0.1, width: 0.2, height: 0.15, style: .solidBlack)
        ]
        let vGraph = ClipFilterGraphBuilder.buildVideoRedactionFilterGraph(boxes: boxes)
        XCTAssertNotNil(vGraph)
        XCTAssertTrue(vGraph?.contains("boxblur=") == true)
        XCTAssertTrue(vGraph?.contains("flags=neighbor") == true)
        XCTAssertTrue(vGraph?.contains("drawbox=") == true)

        let aGraphMute = ClipFilterGraphBuilder.buildAudioRedactionFilterGraph(ranges: [
            AudioRedactionRange(startSeconds: 1.0, endSeconds: 2.5, style: .mute)
        ])
        XCTAssertEqual(aGraphMute, "volume=0:enable='between(t,1.000,2.500)'")

        let aGraphBleep = ClipFilterGraphBuilder.buildAudioRedactionFilterGraph(ranges: [
            AudioRedactionRange(startSeconds: 0.5, endSeconds: 1.5, style: .bleep)
        ])
        XCTAssertTrue(aGraphBleep?.contains("sine=frequency=1000") == true)
        XCTAssertTrue(aGraphBleep?.contains("amix=inputs=2") == true)
    }

    func testInteractiveWaveformDragReplayRangeLifecycle() {
        var state = makeLoadedState(position: MediaTime(seconds: 25.0), paused: false)
        let session = state.sessionID

        // Dragging across 14.0s -> 18.5s on the waveform starts a clean replay range at 0.85x
        let effects = PlaybackReducer.reduce(
            state: &state,
            event: .intent(.replayRange(start: MediaTime(seconds: 14.0), end: MediaTime(seconds: 18.5)))
        )
        guard case .seeking(let plan, _, _, _, _, _) = state.replayState else {
            return XCTFail("Expected seeking state for waveform drag replay")
        }
        XCTAssertEqual(plan.start, MediaTime(seconds: 14.0))
        XCTAssertEqual(plan.anchor, MediaTime(seconds: 18.5))
        XCTAssertEqual(plan.requestedSpeed, 0.85)
        XCTAssertEqual(plan.temporaryProfile, .dialogue)
        XCTAssertTrue(effects.contains {
            if case .engineSeek(_, let target, true, _, _) = $0 { return target == MediaTime(seconds: 14.0) }
            return false
        })

        confirmActiveSeek(state: &state)
        XCTAssertTrue(state.replayState.isReplaying)

        // Reaching end of dragged range (18.5s) restores normal speed & profile without seeking again
        let exitEffects = PlaybackReducer.reduce(state: &state, event: .replayBoundaryCheck(
            sessionID: session,
            replayID: plan.id,
            observedPosition: MediaTime(seconds: 18.52)
        ))
        XCTAssertEqual(state.replayState, .inactive)
        XCTAssertEqual(state.appliedSpeed, 1.0)
        XCTAssertEqual(state.appliedProfile, .original)
        XCTAssertFalse(exitEffects.contains { if case .engineSeek = $0 { return true }; return false })
    }

    // MARK: - Helpers

    private func makeLoadedState(position: MediaTime, paused: Bool) -> PlayerState {
        var state = PlayerState(preferences: UserPreferences())
        _ = PlaybackReducer.reduce(state: &state, event: .intent(.open(
            filePath: "/tmp/test.mkv",
            filename: "test.mkv",
            fingerprint: MediaFingerprint(rawValue: "fp-1"),
            resumePosition: nil,
            rememberedAudioTrack: nil,
            rememberedSubtitleTrack: nil
        )))
        let tracks = [
            MediaTrack(id: 1, ffIndex: 0, kind: .video, codec: "h264"),
            MediaTrack(id: 1, ffIndex: 1, kind: .audio, language: "en", codec: "aac", channelCount: 2, isDefault: true),
            MediaTrack(id: 2, ffIndex: 2, kind: .audio, language: "de", codec: "ac3", channelCount: 6, isDefault: false)
        ]
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.fileLoaded(
            sessionID: state.sessionID,
            tracks: tracks,
            duration: MediaTime(seconds: 120),
            isSeekable: true,
            demuxerStartTime: .zero
        )))
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.positionChanged(
            sessionID: state.sessionID,
            position: position
        )))
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.pauseStateChanged(
            sessionID: state.sessionID,
            isPaused: paused
        )))
        return state
    }

    private func confirmActiveSeek(state: inout PlayerState) {
        guard case .seeking(let plan, let req?, _, _, _, _) = state.replayState else {
            XCTFail("Expected seeking state")
            return
        }
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.commandReply(
            sessionID: state.sessionID, requestID: req, succeeded: true, errorMessage: nil
        )))
        _ = PlaybackReducer.reduce(state: &state, event: .engine(.playbackRestart(
            sessionID: state.sessionID, position: plan.start
        )))
    }
}

private struct SeededGenerator {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

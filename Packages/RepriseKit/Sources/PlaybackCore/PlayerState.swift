public enum PlaybackPhase: Sendable, Hashable {
    case idle
    case loading(filename: String)
    case ready
    case failed(filename: String, reason: String)
}

public enum RenderBackendKind: String, Sendable, Hashable, Codable {
    case openGL
    case softwareFallback
    case unavailable

    public var displayName: String {
        switch self {
        case .openGL: return "OpenGL (libmpv)"
        case .softwareFallback: return "Software Bitmap Fallback"
        case .unavailable: return "Unavailable"
        }
    }
}

public struct EngineCapabilities: Sendable, Hashable {
    public let mpvClientAPIVersion: String
    public let mpvVersion: String
    public let ffmpegSummary: String
    public let hasLibass: Bool
    public let hasVideoToolbox: Bool
    public let hasNeuralDenoiser: Bool
    public let missingAudioFilters: [String]
    public let renderBackend: RenderBackendKind
    public let activeDecoder: String?
    public let droppedFrames: Int64

    public init(
        mpvClientAPIVersion: String = "Unknown",
        mpvVersion: String = "Unknown",
        ffmpegSummary: String = "Unknown",
        hasLibass: Bool = true,
        hasVideoToolbox: Bool = true,
        hasNeuralDenoiser: Bool = true,
        missingAudioFilters: [String] = [],
        renderBackend: RenderBackendKind = .openGL,
        activeDecoder: String? = nil,
        droppedFrames: Int64 = 0
    ) {
        self.mpvClientAPIVersion = mpvClientAPIVersion
        self.mpvVersion = mpvVersion
        self.ffmpegSummary = ffmpegSummary
        self.hasLibass = hasLibass
        self.hasVideoToolbox = hasVideoToolbox
        self.hasNeuralDenoiser = hasNeuralDenoiser
        self.missingAudioFilters = missingAudioFilters
        self.renderBackend = renderBackend
        self.activeDecoder = activeDecoder
        self.droppedFrames = droppedFrames
    }

    public var audioFiltersAvailable: Bool {
        missingAudioFilters.isEmpty
    }

    public var neuralDenoiserAvailable: Bool {
        audioFiltersAvailable && hasNeuralDenoiser
    }
}

public enum AudioTrackStatus: Sendable, Hashable {
    case healthy
    case undecodable(message: String)
    case silentOnly
}

public enum ReplayState: Sendable, Hashable {
    case inactive
    case seeking(
        plan: ReplayPlan,
        seekRequestID: RequestID?,
        receivedCommandReply: Bool,
        receivedRestart: Bool,
        confirmedPosition: MediaTime?,
        pendingRestartRequested: Bool
    )
    case replaying(
        plan: ReplayPlan,
        userChangedPlayIntent: Bool,
        userOverrodeProfile: Bool,
        userOverrodeSpeed: Bool,
        userOverrodeCaptionMode: Bool
    )
    case recoveryPaused(plan: ReplayPlan, reason: String)

    public var activePlan: ReplayPlan? {
        switch self {
        case .inactive:
            return nil
        case .seeking(let plan, _, _, _, _, _),
             .replaying(let plan, _, _, _, _),
             .recoveryPaused(let plan, _):
            return plan
        }
    }

    public var isActive: Bool {
        if case .inactive = self { return false }
        return true
    }

    public var isSeeking: Bool {
        if case .seeking = self { return true }
        return false
    }

    public var isReplaying: Bool {
        if case .replaying = self { return true }
        return false
    }

    public var isRecoveryPaused: Bool {
        if case .recoveryPaused = self { return true }
        return false
    }
}

public struct LoadedMediaContext: Sendable, Hashable {
    public let sessionID: SessionID
    public let filePath: String
    public let filename: String
    public let fingerprint: MediaFingerprint?
    public let resumePosition: MediaTime?
    public let rememberedAudioTrack: StableTrackDescriptor?
    public let rememberedSubtitleTrack: StableTrackDescriptor?

    public init(
        sessionID: SessionID,
        filePath: String,
        filename: String,
        fingerprint: MediaFingerprint? = nil,
        resumePosition: MediaTime? = nil,
        rememberedAudioTrack: StableTrackDescriptor? = nil,
        rememberedSubtitleTrack: StableTrackDescriptor? = nil
    ) {
        self.sessionID = sessionID
        self.filePath = filePath
        self.filename = filename
        self.fingerprint = fingerprint
        self.resumePosition = resumePosition
        self.rememberedAudioTrack = rememberedAudioTrack
        self.rememberedSubtitleTrack = rememberedSubtitleTrack
    }
}

/// Complete mutable reducer state owned exclusively inside `PlaybackCore`.
public struct PlayerState: Sendable, Hashable {
    public var nextSessionID: SessionID = SessionID(rawValue: 1)
    public var nextReplayID: ReplayID = ReplayID(rawValue: 1)
    public var nextRequestID: RequestID = RequestID(rawValue: 1)

    public var sessionID: SessionID = .none
    public var trackRevision: TrackRevision = .initial
    public var phase: PlaybackPhase = .idle
    public var media: LoadedMediaContext?

    public var tracks: [MediaTrack] = []
    public var selectedAudioTrackID: Int?
    public var selectedSubtitleTrackID: Int?
    public var audioStatus: AudioTrackStatus = .healthy

    public var position: MediaTime = .zero
    public var duration: MediaTime = .zero
    public var isSeekable: Bool = false
    public var demuxerStartTime: MediaTime = .zero

    /// User's desired steady-state playback intent (kept separate from temporary replay state).
    public var playbackIntent: PlaybackIntent = .paused
    /// Actual engine paused flag reported by `libmpv`.
    public var enginePaused: Bool = true
    public var isBuffering: Bool = false
    public var reachedEOF: Bool = false

    /// User's desired persistent settings for the current session (never polluted by replay overrides).
    public var userSpeed: Double = 1.0
    public var userProfile: ListeningProfile = .original
    public var lastEnhancedProfile: ListeningProfile = .dialogue
    public var userVideoPreset: VideoPreset = .original
    public var userCaptionMode: CaptionMode = .onReplay
    /// Volume in `0.0...1.0` (kept at or below unity per Audio Design spec).
    public var volume: Double = 1.0
    public var isMuted: Bool = false
    public var manualAudioDelay: MediaTime = .zero
    public var manualSubtitleDelay: MediaTime = .zero

    /// Currently applied engine values (may differ from desired values during replay or in-flight writes).
    public var appliedSpeed: Double = 1.0
    public var appliedProfile: ListeningProfile = .original
    public var appliedSubtitlesVisible: Bool = false

    public var preferences: UserPreferences
    public var replayState: ReplayState = .inactive
    public var observedCues: [SubtitleCue] = []
    public var speechEvidence: SpeechEvidenceSnapshot = .empty()
    public var capabilities: EngineCapabilities = EngineCapabilities()

    /// Transient inline toast message (e.g., caption mode cycle feedback or audio filter fallback notice).
    public var statusNotice: String?
    /// Non-blocking banner for backend fallback or recoverable errors.
    public var recoverableError: String?

    public init(preferences: UserPreferences = UserPreferences()) {
        self.preferences = preferences
        self.userSpeed = preferences.defaultSpeed
        self.userProfile = preferences.defaultListeningProfile
        self.userVideoPreset = preferences.defaultVideoPreset
        self.userCaptionMode = preferences.defaultCaptionMode
        if preferences.defaultListeningProfile.isEnhanced {
            self.lastEnhancedProfile = preferences.defaultListeningProfile
        }
    }

    public var selectedAudioTrack: MediaTrack? {
        guard let id = selectedAudioTrackID else { return nil }
        return tracks.first { $0.kind == .audio && $0.id == id }
    }

    public var selectedSubtitleTrack: MediaTrack? {
        guard let id = selectedSubtitleTrackID else { return nil }
        return tracks.first { $0.kind == .subtitle && $0.id == id }
    }

    public var effectiveSpeed: Double {
        if case .replaying(let plan, _, _, let userOverrodeSpeed, _) = replayState, !userOverrodeSpeed {
            return plan.requestedSpeed
        }
        if case .seeking(let plan, _, _, _, _, _) = replayState {
            return plan.requestedSpeed
        }
        return userSpeed
    }

    public var effectiveProfile: ListeningProfile {
        if case .replaying(let plan, _, let userOverrodeProfile, _, _) = replayState, !userOverrodeProfile {
            return plan.temporaryProfile
        }
        if case .seeking(let plan, _, _, _, _, _) = replayState {
            return plan.temporaryProfile
        }
        return userProfile
    }

    public var effectiveSubtitlesVisible: Bool {
        guard selectedSubtitleTrack != nil else { return false }
        if case .replaying(let plan, _, _, _, let userOverrodeCaptionMode) = replayState {
            if userOverrodeCaptionMode {
                return userCaptionMode == .always
            }
            if plan.revealCaptionsTemporarily {
                return true
            }
            return userCaptionMode == .always
        }
        if case .seeking(let plan, _, _, _, _, _) = replayState {
            if plan.revealCaptionsTemporarily {
                return true
            }
            return userCaptionMode == .always
        }
        return userCaptionMode == .always
    }

    /// Produces an immutable, Sendable snapshot for SwiftUI views.
    public var snapshot: PlaybackSnapshot {
        PlaybackSnapshot(
            sessionID: sessionID,
            trackRevision: trackRevision,
            phase: phase,
            filename: media?.filename,
            tracks: tracks,
            selectedAudioTrack: selectedAudioTrack,
            selectedSubtitleTrack: selectedSubtitleTrack,
            audioStatus: audioStatus,
            position: position,
            duration: duration,
            isSeekable: isSeekable,
            playbackIntent: playbackIntent,
            isPaused: enginePaused,
            isBuffering: isBuffering,
            userSpeed: userSpeed,
            effectiveSpeed: effectiveSpeed,
            userProfile: userProfile,
            effectiveProfile: effectiveProfile,
            lastEnhancedProfile: lastEnhancedProfile,
            videoPreset: userVideoPreset,
            captionMode: userCaptionMode,
            subtitlesVisible: effectiveSubtitlesVisible,
            volume: volume,
            isMuted: isMuted,
            manualAudioDelay: manualAudioDelay,
            manualSubtitleDelay: manualSubtitleDelay,
            replayState: replayState,
            observedCues: observedCues,
            speechEvidence: speechEvidence,
            capabilities: capabilities,
            statusNotice: statusNotice,
            recoverableError: recoverableError
        )
    }

    mutating func allocateSessionID() -> SessionID {
        let id = nextSessionID
        nextSessionID = nextSessionID.next()
        return id
    }

    mutating func allocateReplayID() -> ReplayID {
        let id = nextReplayID
        nextReplayID = nextReplayID.next()
        return id
    }

    mutating func allocateRequestID() -> RequestID {
        let id = nextRequestID
        nextRequestID = nextRequestID.next()
        return id
    }
}

/// Immutable value snapshot rendered by `RepriseApp`. Views never hold C pointers or mutable core state.
public struct PlaybackSnapshot: Sendable, Hashable {
    public let sessionID: SessionID
    public let trackRevision: TrackRevision
    public let phase: PlaybackPhase
    public let filename: String?
    public let tracks: [MediaTrack]
    public let selectedAudioTrack: MediaTrack?
    public let selectedSubtitleTrack: MediaTrack?
    public let audioStatus: AudioTrackStatus
    public let position: MediaTime
    public let duration: MediaTime
    public let isSeekable: Bool
    public let playbackIntent: PlaybackIntent
    public let isPaused: Bool
    public let isBuffering: Bool
    public let userSpeed: Double
    public let effectiveSpeed: Double
    public let userProfile: ListeningProfile
    public let effectiveProfile: ListeningProfile
    public let lastEnhancedProfile: ListeningProfile
    public let videoPreset: VideoPreset
    public let captionMode: CaptionMode
    public let subtitlesVisible: Bool
    public let volume: Double
    public let isMuted: Bool
    public let manualAudioDelay: MediaTime
    public let manualSubtitleDelay: MediaTime
    public let replayState: ReplayState
    public let observedCues: [SubtitleCue]
    public let speechEvidence: SpeechEvidenceSnapshot
    public let capabilities: EngineCapabilities
    public let statusNotice: String?
    public let recoverableError: String?

    public var audioTracks: [MediaTrack] {
        tracks.filter { $0.kind == .audio }
    }

    public var subtitleTracks: [MediaTrack] {
        tracks.filter { $0.kind == .subtitle }
    }

    public var hasLoadedMedia: Bool {
        if case .ready = phase { return true }
        return false
    }

    public var progressFraction: Double {
        guard duration.microseconds > 0 else { return 0 }
        let ratio = Double(position.microseconds) / Double(duration.microseconds)
        return Swift.max(0.0, Swift.min(1.0, ratio))
    }

    public var replayIntervalFractions: (start: Double, end: Double)? {
        guard let plan = replayState.activePlan, duration.microseconds > 0 else { return nil }
        let s = Swift.max(0.0, Swift.min(1.0, Double(plan.start.microseconds) / Double(duration.microseconds)))
        let e = Swift.max(s, Swift.min(1.0, Double(plan.anchor.microseconds) / Double(duration.microseconds)))
        return (s, e)
    }
}

public enum ListeningProfile: String, CaseIterable, Sendable, Hashable, Codable {
    case original
    case dialogue
    case night
    case voiceIsolation

    public var displayName: String {
        switch self {
        case .original: return "Original"
        case .dialogue: return "Dialogue"
        case .night: return "Night"
        case .voiceIsolation: return "Voice Isolation"
        }
    }

    /// Compact label used in segmented controls.
    public var compactName: String {
        switch self {
        case .original: return "Original"
        case .dialogue: return "Dialogue"
        case .night: return "Night"
        case .voiceIsolation: return "Isolate"
        }
    }

    public var shortDescription: String {
        switch self {
        case .original: return "Bypass"
        case .dialogue: return "Speech presence"
        case .night: return "Smaller level swings"
        case .voiceIsolation: return "Neural RNNoise denoising + clarity"
        }
    }

    public var isEnhanced: Bool {
        self != .original
    }

    public var requiresNeuralDenoiser: Bool {
        self == .voiceIsolation
    }
}

/// Lightweight GPU-accelerated video enhancement presets applied natively inside `libmpv`'s OpenGL renderer.
public enum VideoPreset: String, CaseIterable, Sendable, Hashable, Codable {
    case original
    case crisp
    case cinema

    public var displayName: String {
        switch self {
        case .original: return "Original"
        case .crisp: return "Crisp"
        case .cinema: return "Cinema"
        }
    }

    public var shortDescription: String {
        switch self {
        case .original: return "Unmodified source"
        case .crisp: return "GPU deband & subtle sharpness"
        case .cinema: return "Smooth gradients & rich contrast"
        }
    }

    public var isEnhanced: Bool {
        self != .original
    }
}

public enum CaptionMode: String, CaseIterable, Sendable, Hashable, Codable {
    case onReplay
    case always
    case off

    public var displayName: String {
        switch self {
        case .onReplay: return "On Replay"
        case .always: return "Always"
        case .off: return "Off"
        }
    }

    /// Cycles `On Replay -> Always -> Off -> On Replay` per Interaction Design spec.
    public func cycled() -> CaptionMode {
        switch self {
        case .onReplay: return .always
        case .always: return .off
        case .off: return .onReplay
        }
    }
}

public struct CaptionAppearanceSettings: Sendable, Hashable, Codable {
    /// Plain-text subtitle font size in points (used by libmpv `sub-font-size`).
    public var fontSize: Int
    /// Background box opacity in `0.0...1.0` for plain-text captions.
    public var backgroundOpacity: Double
    /// Bottom safe-area margin percentage (`0...25`) preserving clear space above transport.
    public var bottomSafeAreaPercent: Int
    /// Preserves authored ASS layout and styling by default.
    public var preserveASSLayout: Bool

    public init(
        fontSize: Int = 44,
        backgroundOpacity: Double = 0.35,
        bottomSafeAreaPercent: Int = 8,
        preserveASSLayout: Bool = true
    ) {
        self.fontSize = Swift.max(20, Swift.min(84, fontSize))
        self.backgroundOpacity = Swift.max(0.0, Swift.min(1.0, backgroundOpacity))
        self.bottomSafeAreaPercent = Swift.max(0, Swift.min(25, bottomSafeAreaPercent))
        self.preserveASSLayout = preserveASSLayout
    }
}

public struct UserPreferences: Sendable, Hashable, Codable {
    public var defaultListeningProfile: ListeningProfile
    public var defaultVideoPreset: VideoPreset
    public var defaultSpeed: Double
    public var defaultCaptionMode: CaptionMode
    public var preferredAudioLanguages: [String]
    public var preferredSubtitleLanguages: [String]
    /// When enabled, `Original` temporarily switches to `Dialogue` during replay.
    public var replayEnhancementEnabled: Bool
    /// Can be disabled if runtime filter replacement produces pops or stalls on a specific setup.
    public var automaticReplayProfileSwitchingEnabled: Bool
    /// When enabled, runs neural RNNoise speech denoising before on-device Apple SpeechAnalyzer transcription.
    public var denoiseBeforeAITranscription: Bool
    /// When enabled, Reprise ignores and never writes viewing records or recent items.
    public var privateSessionEnabled: Bool
    public var captionAppearance: CaptionAppearanceSettings

    public init(
        defaultListeningProfile: ListeningProfile = .original,
        defaultVideoPreset: VideoPreset = .original,
        defaultSpeed: Double = 1.0,
        defaultCaptionMode: CaptionMode = .onReplay,
        preferredAudioLanguages: [String] = ["en", "de"],
        preferredSubtitleLanguages: [String] = ["en", "de"],
        replayEnhancementEnabled: Bool = true,
        automaticReplayProfileSwitchingEnabled: Bool = true,
        denoiseBeforeAITranscription: Bool = true,
        privateSessionEnabled: Bool = false,
        captionAppearance: CaptionAppearanceSettings = CaptionAppearanceSettings()
    ) {
        self.defaultListeningProfile = defaultListeningProfile
        self.defaultVideoPreset = defaultVideoPreset
        self.defaultSpeed = defaultSpeed
        self.defaultCaptionMode = defaultCaptionMode
        self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages
        self.replayEnhancementEnabled = replayEnhancementEnabled
        self.automaticReplayProfileSwitchingEnabled = automaticReplayProfileSwitchingEnabled
        self.denoiseBeforeAITranscription = denoiseBeforeAITranscription
        self.privateSessionEnabled = privateSessionEnabled
        self.captionAppearance = captionAppearance
    }

    private enum CodingKeys: String, CodingKey {
        case defaultListeningProfile
        case defaultVideoPreset
        case defaultSpeed
        case defaultCaptionMode
        case preferredAudioLanguages
        case preferredSubtitleLanguages
        case replayEnhancementEnabled
        case automaticReplayProfileSwitchingEnabled
        case denoiseBeforeAITranscription
        case privateSessionEnabled
        case captionAppearance
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.defaultListeningProfile = try c.decodeIfPresent(ListeningProfile.self, forKey: .defaultListeningProfile) ?? .original
        self.defaultVideoPreset = try c.decodeIfPresent(VideoPreset.self, forKey: .defaultVideoPreset) ?? .original
        self.defaultSpeed = try c.decodeIfPresent(Double.self, forKey: .defaultSpeed) ?? 1.0
        self.defaultCaptionMode = try c.decodeIfPresent(CaptionMode.self, forKey: .defaultCaptionMode) ?? .onReplay
        self.preferredAudioLanguages = try c.decodeIfPresent([String].self, forKey: .preferredAudioLanguages) ?? ["en", "de"]
        self.preferredSubtitleLanguages = try c.decodeIfPresent([String].self, forKey: .preferredSubtitleLanguages) ?? ["en", "de"]
        self.replayEnhancementEnabled = try c.decodeIfPresent(Bool.self, forKey: .replayEnhancementEnabled) ?? true
        self.automaticReplayProfileSwitchingEnabled = try c.decodeIfPresent(Bool.self, forKey: .automaticReplayProfileSwitchingEnabled) ?? true
        self.denoiseBeforeAITranscription = try c.decodeIfPresent(Bool.self, forKey: .denoiseBeforeAITranscription) ?? true
        self.privateSessionEnabled = try c.decodeIfPresent(Bool.self, forKey: .privateSessionEnabled) ?? false
        self.captionAppearance = try c.decodeIfPresent(CaptionAppearanceSettings.self, forKey: .captionAppearance) ?? CaptionAppearanceSettings()
    }
}

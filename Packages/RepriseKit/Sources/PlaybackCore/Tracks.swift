public enum TrackKind: String, Sendable, Hashable, Codable {
    case video
    case audio
    case subtitle
}

/// Stable cross-session track description.
/// Runtime engine IDs (`aid`, `sid`) belong only to the current file load and are never persisted.
public struct StableTrackDescriptor: Sendable, Hashable, Codable {
    public let kind: TrackKind
    public let language: String?
    public let title: String?
    public let codec: String?
    public let channelCount: Int?
    public let isForced: Bool
    public let isHearingImpaired: Bool
    public let isVisualImpaired: Bool
    public let isCommentary: Bool
    public let isExternal: Bool
    public let externalFilename: String?

    public init(
        kind: TrackKind,
        language: String? = nil,
        title: String? = nil,
        codec: String? = nil,
        channelCount: Int? = nil,
        isForced: Bool = false,
        isHearingImpaired: Bool = false,
        isVisualImpaired: Bool = false,
        isCommentary: Bool = false,
        isExternal: Bool = false,
        externalFilename: String? = nil
    ) {
        self.kind = kind
        self.language = language?.lowercased()
        self.title = title
        self.codec = codec?.lowercased()
        self.channelCount = channelCount
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isVisualImpaired = isVisualImpaired
        self.isCommentary = isCommentary
        self.isExternal = isExternal
        self.externalFilename = externalFilename
    }
}

public struct MediaTrack: Sendable, Hashable, Identifiable, Codable {
    /// Runtime engine track ID (`aid` / `sid` / `vid`), valid only for the current file load.
    public let id: Int
    /// Underlying FFmpeg stream index (`ff-index`), validated separately by `SpeechIndex`.
    public let ffIndex: Int?
    public let kind: TrackKind
    public let language: String?
    public let title: String?
    public let codec: String?
    public let channelCount: Int?
    public let isDefault: Bool
    public let isForced: Bool
    public let isHearingImpaired: Bool
    public let isVisualImpaired: Bool
    public let isCommentary: Bool
    public let isBitmap: Bool
    public let isExternal: Bool
    public let isSelected: Bool
    public let externalFilename: String?

    public init(
        id: Int,
        ffIndex: Int? = nil,
        kind: TrackKind,
        language: String? = nil,
        title: String? = nil,
        codec: String? = nil,
        channelCount: Int? = nil,
        isDefault: Bool = false,
        isForced: Bool = false,
        isHearingImpaired: Bool = false,
        isVisualImpaired: Bool = false,
        isCommentary: Bool = false,
        isBitmap: Bool = false,
        isExternal: Bool = false,
        isSelected: Bool = false,
        externalFilename: String? = nil
    ) {
        self.id = id
        self.ffIndex = ffIndex
        self.kind = kind
        self.language = language
        self.title = title
        self.codec = codec
        self.channelCount = channelCount
        self.isDefault = isDefault
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isVisualImpaired = isVisualImpaired
        self.isCommentary = isCommentary
        self.isBitmap = isBitmap
        self.isExternal = isExternal
        self.isSelected = isSelected
        self.externalFilename = externalFilename
    }

    /// True when the track is not explicitly tagged as commentary or audio description.
    public var isMainTrack: Bool {
        if isCommentary || isVisualImpaired {
            return false
        }
        if let loweredTitle = title?.lowercased() {
            if loweredTitle.contains("commentary") ||
                loweredTitle.contains("audio description") ||
                loweredTitle.contains("descriptive") ||
                loweredTitle.contains("kommentar") {
                return false
            }
        }
        return true
    }

    public var isTimedTextTrack: Bool {
        kind == .subtitle && !isBitmap
    }

    public var stableDescriptor: StableTrackDescriptor {
        StableTrackDescriptor(
            kind: kind,
            language: language,
            title: title,
            codec: codec,
            channelCount: channelCount,
            isForced: isForced,
            isHearingImpaired: isHearingImpaired,
            isVisualImpaired: isVisualImpaired,
            isCommentary: isCommentary,
            isExternal: isExternal,
            externalFilename: externalFilename
        )
    }

    /// Displays language, title, codec, and channel count when available.
    public var displayLabel: String {
        var parts: [String] = []
        if let lang = normalizedLanguageDisplay {
            parts.append(lang)
        }
        if let title, !title.isEmpty {
            parts.append(title)
        }
        if let codec, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if kind == .audio, let channels = channelCount, channels > 0 {
            switch channels {
            case 1: parts.append("Mono")
            case 2: parts.append("Stereo")
            case 6: parts.append("5.1")
            case 8: parts.append("7.1")
            default: parts.append("\(channels)ch")
            }
        }
        if isForced { parts.append("Forced") }
        if isHearingImpaired { parts.append("SDH") }
        if isBitmap { parts.append("Bitmap") }
        if isExternal { parts.append("External") }
        return parts.isEmpty ? "Track \(id)" : parts.joined(separator: " · ")
    }

    public var shortLanguageLabel: String {
        if let lang = normalizedLanguageDisplay {
            if let title, !title.isEmpty, title.lowercased() != lang.lowercased() {
                return "\(lang) (\(title))"
            }
            return lang
        }
        if let title, !title.isEmpty {
            return title
        }
        return "Track \(id)"
    }

    private var normalizedLanguageDisplay: String? {
        guard let raw = language?.trimmedWhitespace, !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "en", "eng": return "English"
        case "de", "deu", "ger": return "German"
        case "fr", "fra", "fre": return "French"
        case "es", "spa": return "Spanish"
        case "it", "ita": return "Italian"
        case "ja", "jpn": return "Japanese"
        case "ko", "kor": return "Korean"
        case "zh", "zho", "chi": return "Chinese"
        case "pt", "por": return "Portuguese"
        case "nl", "nld", "dut": return "Dutch"
        case "und": return "Undetermined"
        default: return raw.uppercased()
        }
    }
}

public enum TrackSelectionPolicy {
    /// Normalizes common ISO-639-1 / ISO-639-2B / ISO-639-2T language codes for matching.
    public static func canonicalLanguage(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmedWhitespace.lowercased(),
              !trimmed.isEmpty,
              trimmed != "und" else {
            return nil
        }
        let primary = trimmed.split(separator: "-").first.map(String.init) ?? trimmed
        switch primary {
        case "en", "eng": return "en"
        case "de", "deu", "ger": return "de"
        case "fr", "fra", "fre": return "fr"
        case "es", "spa": return "es"
        case "it", "ita": return "it"
        case "ja", "jpn": return "ja"
        case "ko", "kor": return "ko"
        case "zh", "zho", "chi": return "zh"
        case "pt", "por": return "pt"
        case "nl", "nld", "dut": return "nl"
        case "ru", "rus": return "ru"
        default: return primary
        }
    }

    public static func languagesMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = canonicalLanguage(lhs), let b = canonicalLanguage(rhs) else {
            return false
        }
        return a == b
    }

    /// Selects an audio track using the spec priority:
    /// 1. Remembered valid stream (only if unambiguous; ambiguous matches go back to file default)
    /// 2. Preferred language (avoiding commentary / audio description when a main track exists)
    /// 3. File default (avoiding commentary / audio description when a main track exists)
    /// 4. First playable track (preferring main tracks)
    public static func selectAudioTrack(
        from allTracks: [MediaTrack],
        remembered: StableTrackDescriptor?,
        preferredLanguages: [String]
    ) -> MediaTrack? {
        let audioTracks = allTracks.filter { $0.kind == .audio }
        guard !audioTracks.isEmpty else { return nil }

        let mainTracks = audioTracks.filter { $0.isMainTrack }
        let candidatePool = mainTracks.isEmpty ? audioTracks : mainTracks

        if let remembered, remembered.kind == .audio {
            switch matchRemembered(remembered, in: audioTracks) {
            case .unique(let track):
                return track
            case .ambiguous:
                // Spec: "Ambiguous matches go back to the file default."
                return fileDefaultOrFirst(in: candidatePool, fallback: audioTracks)
            case .none:
                break
            }
        }

        for preferred in preferredLanguages {
            if let match = candidatePool.first(where: { languagesMatch($0.language, preferred) && $0.isDefault }) {
                return match
            }
            if let match = candidatePool.first(where: { languagesMatch($0.language, preferred) }) {
                return match
            }
        }

        return fileDefaultOrFirst(in: candidatePool, fallback: audioTracks)
    }

    /// Selects a subtitle track using the spec priority (Page 13):
    /// 1. Remembered selection (respecting explicitly selected forced or accessibility tracks)
    /// 2. Full captions in the active audio language (preferring timed text over bitmap)
    /// 3. Full captions in the user's preferred language (preferring timed text over bitmap)
    /// Does not silently substitute an unrelated language.
    public static func selectSubtitleTrack(
        from allTracks: [MediaTrack],
        audioLanguage: String?,
        remembered: StableTrackDescriptor?,
        preferredLanguages: [String]
    ) -> MediaTrack? {
        let subTracks = allTracks.filter { $0.kind == .subtitle }
        guard !subTracks.isEmpty else { return nil }

        if let remembered, remembered.kind == .subtitle {
            switch matchRemembered(remembered, in: subTracks) {
            case .unique(let track):
                return track
            case .ambiguous:
                // Fall back to file default if compatible, otherwise nil.
                if let fileDefault = subTracks.first(where: { $0.isDefault && !$0.isForced }) {
                    return fileDefault
                }
                return subTracks.first(where: { $0.isDefault })
            case .none:
                break
            }
        }

        let fullTracks = subTracks.filter { !$0.isForced && $0.isMainTrack }

        // Prefer full captions in the audio language (text before bitmap).
        if let audioLang = canonicalLanguage(audioLanguage) {
            if let textMatch = fullTracks.first(where: { $0.isTimedTextTrack && languagesMatch($0.language, audioLang) }) {
                return textMatch
            }
            if let anyMatch = fullTracks.first(where: { languagesMatch($0.language, audioLang) }) {
                return anyMatch
            }
        }

        // Next prefer full captions in user's preferred languages.
        for preferred in preferredLanguages {
            if let textMatch = fullTracks.first(where: { $0.isTimedTextTrack && languagesMatch($0.language, preferred) }) {
                return textMatch
            }
            if let anyMatch = fullTracks.first(where: { languagesMatch($0.language, preferred) }) {
                return anyMatch
            }
        }

        // If audio language is unknown/undetermined, accept an explicit default or external full text track.
        if canonicalLanguage(audioLanguage) == nil {
            if let external = fullTracks.first(where: { $0.isExternal && $0.isTimedTextTrack }) {
                return external
            }
            if let fileDefault = fullTracks.first(where: { $0.isDefault }) {
                return fileDefault
            }
        }

        // Do not silently substitute an unrelated language.
        return nil
    }

    private enum RememberedMatch {
        case unique(MediaTrack)
        case ambiguous
        case none
    }

    private static func matchRemembered(
        _ descriptor: StableTrackDescriptor,
        in tracks: [MediaTrack]
    ) -> RememberedMatch {
        // Exact match across all stable properties first.
        let exact = tracks.filter { $0.stableDescriptor == descriptor }
        if exact.count == 1 { return .unique(exact[0]) }
        if exact.count > 1 { return .ambiguous }

        // Secondary match by language + flags + codec/title when available.
        let narrowed = tracks.filter { track in
            let langOK = descriptor.language == nil || languagesMatch(track.language, descriptor.language)
            let titleOK = descriptor.title == nil || track.title == descriptor.title
            let forcedOK = track.isForced == descriptor.isForced
            let commentaryOK = track.isCommentary == descriptor.isCommentary
            let externalOK = track.isExternal == descriptor.isExternal
            return langOK && titleOK && forcedOK && commentaryOK && externalOK
        }
        if narrowed.count == 1 { return .unique(narrowed[0]) }
        if narrowed.count > 1 { return .ambiguous }
        return .none
    }

    private static func fileDefaultOrFirst(in primary: [MediaTrack], fallback: [MediaTrack]) -> MediaTrack? {
        if let def = primary.first(where: { $0.isDefault }) {
            return def
        }
        if let first = primary.first {
            return first
        }
        return fallback.first(where: { $0.isDefault }) ?? fallback.first
    }
}

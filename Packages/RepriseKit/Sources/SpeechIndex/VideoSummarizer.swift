import CFFmpeg
import Foundation
import NaturalLanguage
import PlaybackCore

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Models

public enum AISummaryProvider: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case appleIntelligence
    case openAI
    case gemini
    case claude

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleIntelligence: return "Apple AI (Local)"
        case .openAI: return "OpenAI"
        case .gemini: return "Google Gemini"
        case .claude: return "Anthropic Claude"
        }
    }

    public var isOnDevice: Bool {
        self == .appleIntelligence
    }

    public var defaultModelName: String {
        switch self {
        case .appleIntelligence: return "Apple Foundation Model"
        case .openAI: return "gpt-4.1-mini"
        case .gemini: return "gemini-2.5-flash"
        case .claude: return "claude-sonnet-4-5"
        }
    }

    public var privacyDescription: String {
        switch self {
        case .appleIntelligence:
            return "100% on-device via Apple Intelligence. Transcript never leaves your Mac."
        case .openAI:
            return "Sends subtitle transcript text over HTTPS to OpenAI using your API key."
        case .gemini:
            return "Sends subtitle transcript text over HTTPS to Google Gemini using your API key."
        case .claude:
            return "Sends subtitle transcript text over HTTPS to Anthropic Claude using your API key."
        }
    }
}

public enum SummaryStyle: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case concise
    case detailed
    case studyNotes

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .concise: return "Concise Overview"
        case .detailed: return "Detailed Breakdown"
        case .studyNotes: return "Study & Key Moments"
        }
    }

    public var systemInstruction: String {
        switch self {
        case .concise:
            return """
            You are a clear, accurate video summarization assistant. Summarize the video based strictly on the provided timed transcript.
            Format your response in clean Markdown with:
            1. **Overview** (3-4 crisp sentences capturing the topic and arc)
            2. **Key Takeaways** (4-6 concise bullet points)
            3. **Notable Moments** (3-5 bullet points starting with `[MM:SS]` timestamps from the transcript)
            Respond in the primary language of the transcript unless asked otherwise. Do not invent facts outside the transcript.
            """
        case .detailed:
            return """
            You are a thorough video summarization assistant. Create a structured chapter-by-chapter summary strictly from the provided timed transcript.
            Format your response in clean Markdown with:
            1. **Executive Summary** (1 short paragraph)
            2. **Timeline & Chapters** (chronological sections labeled with `[MM:SS]` timestamps and concise explanations)
            3. **Key Quotes & Themes** (important lines or concepts mentioned in the video)
            Respond in the primary language of the transcript unless asked otherwise. Do not invent facts outside the transcript.
            """
        case .studyNotes:
            return """
            You are a learning & study assistant. Turn the provided timed video transcript into clear, high-signal study notes.
            Format your response in clean Markdown with:
            1. **Core Thesis** (2 sentences)
            2. **Structured Notes & Concepts** (grouped bullet points with definitions or examples mentioned)
            3. **Moments to Rewatch** (`[MM:SS]` timestamps pointing to the densest or most important lines)
            Respond in the primary language of the transcript unless asked otherwise.
            """
        }
    }
}

public struct SummaryTimestampMoment: Sendable, Hashable, Identifiable {
    public var id: String { "\(time.microseconds)-\(label)" }
    public let time: MediaTime
    public let label: String

    public init(time: MediaTime, label: String) {
        self.time = time
        self.label = label
    }
}

public struct VideoSummaryResult: Sendable, Hashable {
    public let provider: AISummaryProvider
    public let modelName: String
    public let style: SummaryStyle
    public let markdown: String
    public let moments: [SummaryTimestampMoment]
    public let transcriptLineCount: Int
    public let transcriptCharacterCount: Int
    public let chunkCount: Int

    public init(
        provider: AISummaryProvider,
        modelName: String,
        style: SummaryStyle,
        markdown: String,
        moments: [SummaryTimestampMoment],
        transcriptLineCount: Int,
        transcriptCharacterCount: Int,
        chunkCount: Int
    ) {
        self.provider = provider
        self.modelName = modelName
        self.style = style
        self.markdown = markdown
        self.moments = moments
        self.transcriptLineCount = transcriptLineCount
        self.transcriptCharacterCount = transcriptCharacterCount
        self.chunkCount = chunkCount
    }
}

public struct AppleIntelligenceAvailability: Sendable, Hashable {
    public let isAvailable: Bool
    public let statusMessage: String

    public init(isAvailable: Bool, statusMessage: String) {
        self.isAvailable = isAvailable
        self.statusMessage = statusMessage
    }
}

public enum VideoSummarizerError: LocalizedError, Sendable {
    case emptyTranscript
    case appleIntelligenceUnavailable(String)
    case missingAPIKey(AISummaryProvider)
    case invalidEndpoint(String)
    case httpError(provider: AISummaryProvider, statusCode: Int, detail: String)
    case malformedResponse(AISummaryProvider)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return "No transcript text is available yet. Generate AI subtitles or load a text subtitle track first."
        case .appleIntelligenceUnavailable(let reason):
            return "Apple Intelligence on-device model is unavailable: \(reason)"
        case .missingAPIKey(let provider):
            return "Enter your \(provider.displayName) API key to summarize with \(provider.displayName)."
        case .invalidEndpoint(let url):
            return "Invalid API endpoint URL: \(url)"
        case .httpError(let provider, let code, let detail):
            return "\(provider.displayName) returned HTTP \(code): \(detail)"
        case .malformedResponse(let provider):
            return "Could not parse the summary response returned by \(provider.displayName)."
        case .cancelled:
            return "Video summarization was cancelled."
        }
    }
}

// MARK: - Subtitle & Transcript Extraction

public enum SubtitleTranscriptLoader {
    /// Parses a local `.srt` or `.vtt` subtitle file into normalized `[MM:SS] dialogue` lines.
    public static func loadTimedTranscript(fromSubtitleFile url: URL) throws -> String {
        let raw = try String(contentsOf: url, encoding: .utf8)
        return parseSRTOrVTT(raw)
    }

    /// Parses raw SRT/VTT text into compact `[MM:SS] text` lines, stripping sequence numbers and HTML/ASS tags.
    public static func parseSRTOrVTT(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")

        var out: [String] = []
        out.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let timingIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingLine = lines[timingIdx]
            let startToken = timingLine.components(separatedBy: "-->").first?.trimmingCharacters(in: .whitespaces) ?? ""
            let timestamp = formatCompactTimestamp(fromCueToken: startToken)

            let bodyLines = lines.dropFirst(timingIdx + 1)
            let joined = bodyLines.joined(separator: " ")
            let cleaned = stripMarkupTags(joined)
            guard !cleaned.isEmpty else { continue }

            if let ts = timestamp {
                out.append("[\(ts)] \(cleaned)")
            } else {
                out.append(cleaned)
            }
        }
        return out.joined(separator: "\n")
    }

    /// Extracts timed `[MM:SS] text` lines directly from an embedded text subtitle stream inside MKV/MP4/MOV/WebM.
    public static func extractEmbeddedSubtitles(
        filePath: String,
        streamIndex: Int = -1,
        demuxerStartTime: MediaTime = .zero
    ) -> String? {
        var outPtr: UnsafeMutablePointer<CChar>?
        var errBuf = [CChar](repeating: 0, count: 256)
        let ret = reprise_extract_embedded_subtitles_text(
            filePath,
            Int32(streamIndex),
            demuxerStartTime.microseconds,
            &outPtr,
            &errBuf,
            errBuf.count
        )
        defer { reprise_audio_free_buffer(outPtr) }
        guard ret == 0, let ptr = outPtr else { return nil }
        let text = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Formats observed in-memory `SubtitleCue` items into a timed transcript string.
    public static func formatObservedCues(_ cues: [SubtitleCue]) -> String {
        cues.map { cue in
            "[\(cue.start.displayTimestamp)] \(cue.plainText)"
        }.joined(separator: "\n")
    }

    private static func formatCompactTimestamp(fromCueToken token: String) -> String? {
        let cleaned = token.replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        if parts.count == 3,
           let h = Int(parts[0]),
           let m = Int(parts[1]),
           let sDouble = Double(parts[2]) {
            let s = Int(sDouble)
            return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
        }
        if parts.count == 2,
           let m = Int(parts[0]),
           let sDouble = Double(parts[1]) {
            return String(format: "%02d:%02d", m, Int(sDouble))
        }
        return nil
    }

    private static func stripMarkupTags(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inAngle = false
        var inBrace = false
        for ch in text {
            if ch == "<" { inAngle = true; continue }
            if ch == ">" && inAngle { inAngle = false; continue }
            if ch == "{" { inBrace = true; continue }
            if ch == "}" && inBrace { inBrace = false; continue }
            if !inAngle && !inBrace {
                result.append(ch)
            }
        }
        return result
            .replacingOccurrences(of: "\\N", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - Multi-Provider Video Summarizer

public struct VideoSummaryRequest: Sendable, Hashable {
    public let provider: AISummaryProvider
    public let modelName: String
    public let style: SummaryStyle
    public let videoTitle: String
    public let transcript: String
    public let customInstruction: String?
    public let apiKey: String?
    /// Optional custom OpenAI-compatible base URL (e.g. `http://localhost:11434/v1` for local Ollama).
    public let customBaseURL: String?

    public init(
        provider: AISummaryProvider,
        modelName: String? = nil,
        style: SummaryStyle = .concise,
        videoTitle: String,
        transcript: String,
        customInstruction: String? = nil,
        apiKey: String? = nil,
        customBaseURL: String? = nil
    ) {
        self.provider = provider
        let chosenModel = modelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.modelName = chosenModel.isEmpty ? provider.defaultModelName : chosenModel
        self.style = style
        self.videoTitle = videoTitle
        self.transcript = transcript
        self.customInstruction = customInstruction
        self.apiKey = apiKey
        self.customBaseURL = customBaseURL
    }
}

public enum VideoSummarizer {
    /// Checks live availability of Apple Intelligence (`FoundationModels.SystemLanguageModel`) on this Mac.
    public static func appleIntelligenceAvailability() -> AppleIntelligenceAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let model = SystemLanguageModel.default
            switch model.availability {
            case .available:
                return AppleIntelligenceAvailability(
                    isAvailable: true,
                    statusMessage: "Ready on-device (Apple Intelligence)"
                )
            case .unavailable(let reason):
                let detail: String
                switch reason {
                case .appleIntelligenceNotEnabled:
                    detail = "Enable Apple Intelligence in System Settings → Apple Intelligence & Siri."
                case .deviceNotEligible:
                    detail = "This Mac is not eligible for Apple Intelligence."
                case .modelNotReady:
                    detail = "Apple Intelligence model assets are still downloading on this Mac."
                @unknown default:
                    detail = "Currently unavailable (\(String(describing: reason)))."
                }
                return AppleIntelligenceAvailability(isAvailable: false, statusMessage: detail)
            }
        }
        #endif
        return AppleIntelligenceAvailability(
            isAvailable: false,
            statusMessage: "Requires macOS 26 or newer with Apple Intelligence."
        )
    }

    /// Splits long timed transcripts along newline boundaries so on-device models never exceed context limits.
    public static func chunkTranscript(_ transcript: String, maxCharactersPerChunk: Int) -> [String] {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharactersPerChunk else {
            return trimmed.isEmpty ? [] : [trimmed]
        }

        let lines = trimmed.components(separatedBy: "\n")
        var chunks: [String] = []
        var current = ""

        for line in lines {
            if !current.isEmpty && (current.count + line.count + 1) > maxCharactersPerChunk {
                chunks.append(current)
                current = ""
            }
            if line.count > maxCharactersPerChunk {
                // Hard wrap unusually long single lines
                var start = line.startIndex
                while start < line.endIndex {
                    let end = line.index(start, offsetBy: maxCharactersPerChunk, limitedBy: line.endIndex) ?? line.endIndex
                    chunks.append(String(line[start..<end]))
                    start = end
                }
            } else {
                if !current.isEmpty { current.append("\n") }
                current.append(line)
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// Extracts clickable `[MM:SS]` or `[H:MM:SS]` timestamped moments from generated Markdown summaries.
    public static func extractMoments(fromMarkdown markdown: String) -> [SummaryTimestampMoment] {
        let pattern = #"\[(\d{1,2}):(\d{2})(?::(\d{2}))?\]\s*(.+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        var moments: [SummaryTimestampMoment] = []
        var seenSeconds = Set<Int>()
        for rawLine in markdown.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: nsRange) else { continue }
            guard let r1 = Range(match.range(at: 1), in: line),
                  let r2 = Range(match.range(at: 2), in: line),
                  let rLabel = Range(match.range(at: 4), in: line) else { continue }

            let totalSec: Int
            if match.range(at: 3).location != NSNotFound,
               let r3 = Range(match.range(at: 3), in: line),
               let h = Int(line[r1]), let m = Int(line[r2]), let s = Int(line[r3]) {
                totalSec = h * 3600 + m * 60 + s
            } else if let m = Int(line[r1]), let s = Int(line[r2]) {
                totalSec = m * 60 + s
            } else {
                continue
            }

            guard !seenSeconds.contains(totalSec) else { continue }
            seenSeconds.insert(totalSec)

            let label = String(line[rLabel])
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " -–—:"))
            guard !label.isEmpty else { continue }
            moments.append(SummaryTimestampMoment(
                time: MediaTime(seconds: Double(totalSec)),
                label: label
            ))
        }
        return moments.sorted { $0.time < $1.time }
    }

    /// Summarizes `request.transcript` using either on-device Apple Intelligence or the selected BYOK cloud provider.
    public static func summarize(
        request: VideoSummaryRequest,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> VideoSummaryResult {
        let trimmed = request.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VideoSummarizerError.emptyTranscript
        }

        let lineCount = trimmed.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count

        switch request.provider {
        case .appleIntelligence:
            return try await summarizeWithAppleIntelligence(
                request: request,
                transcript: trimmed,
                lineCount: lineCount,
                onStatus: onStatus
            )
        case .openAI:
            return try await summarizeWithOpenAI(
                request: request,
                transcript: trimmed,
                lineCount: lineCount,
                onStatus: onStatus
            )
        case .gemini:
            return try await summarizeWithGemini(
                request: request,
                transcript: trimmed,
                lineCount: lineCount,
                onStatus: onStatus
            )
        case .claude:
            return try await summarizeWithClaude(
                request: request,
                transcript: trimmed,
                lineCount: lineCount,
                onStatus: onStatus
            )
        }
    }

    // MARK: - On-Device Apple Intelligence (FoundationModels)

    private static func summarizeWithAppleIntelligence(
        request: VideoSummaryRequest,
        transcript: String,
        lineCount: Int,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> VideoSummaryResult {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), appleIntelligenceAvailability().isAvailable {
            // Apple on-device Foundation Model has ~4K token context (~5,500 chars comfortably with prompt & response headroom).
            let chunks = chunkTranscript(transcript, maxCharactersPerChunk: 5_500)
            let extra = extraInstructionClause(request.customInstruction)

            let finalMarkdown: String
            if chunks.count <= 1 {
                onStatus?("Summarizing on-device with Apple Intelligence…")
                try Task.checkCancellation()
                let session = LanguageModelSession(instructions: request.style.systemInstruction)
                let prompt = """
                Video title: \(request.videoTitle)
                \(extra)
                Timed transcript:
                \(chunks[0])
                """
                let response = try await session.respond(to: prompt)
                finalMarkdown = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                var partials: [String] = []
                partials.reserveCapacity(chunks.count)
                for (idx, chunk) in chunks.enumerated() {
                    try Task.checkCancellation()
                    onStatus?("Apple Intelligence summarizing part \(idx + 1) of \(chunks.count)…")
                    let mapSession = LanguageModelSession(
                        instructions: "Summarize this section of a video transcript into 4-6 concise bullet points preserving key `[MM:SS]` timestamps. Respond in the transcript's language."
                    )
                    let mapResp = try await mapSession.respond(to: "Section \(idx + 1) of \(chunks.count) (\(request.videoTitle)):\n\(chunk)")
                    partials.append("Part \(idx + 1):\n\(mapResp.content)")
                }

                try Task.checkCancellation()
                onStatus?("Synthesizing final video summary on-device…")
                let mergedNotes = partials.joined(separator: "\n\n")
                let clippedNotes = String(mergedNotes.prefix(6_500))
                let reduceSession = LanguageModelSession(instructions: request.style.systemInstruction)
                let reducePrompt = """
                Video title: \(request.videoTitle)
                \(extra)
                Combined section notes from the full video:
                \(clippedNotes)
                """
                let response = try await reduceSession.respond(to: reducePrompt)
                finalMarkdown = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            return VideoSummaryResult(
                provider: .appleIntelligence,
                modelName: "Apple Intelligence (FoundationModels)",
                style: request.style,
                markdown: finalMarkdown,
                moments: extractMoments(fromMarkdown: finalMarkdown),
                transcriptLineCount: lineCount,
                transcriptCharacterCount: transcript.count,
                chunkCount: max(1, chunks.count)
            )
        }
        #endif

        // Automatic 100% on-device fallback via Apple NaturalLanguage framework when Apple Intelligence
        // FoundationModels is unavailable or region/device-restricted on this Mac.
        onStatus?("Summarizing on-device with Apple NaturalLanguage…")
        try Task.checkCancellation()
        return summarizeLocallyWithNaturalLanguage(
            request: request,
            transcript: transcript,
            lineCount: lineCount
        )
    }

    /// 100% on-device multilingual extractive summarizer built on Apple's `NaturalLanguage` framework.
    /// Runs locally on every Mac (including regions where Apple Intelligence is ineligible) with zero cloud upload.
    public static func summarizeLocallyWithNaturalLanguage(
        request: VideoSummaryRequest,
        transcript: String,
        lineCount: Int
    ) -> VideoSummaryResult {
        struct TimedEntry {
            let timestamp: String?
            let text: String
            let tokens: [String]
            let index: Int
        }

        let rawLines = transcript
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let tsRegex = try? NSRegularExpression(pattern: #"^\[(\d{1,2}:\d{2}(?::\d{2})?)\]\s*(.+)$"#)
        let tokenizer = NLTokenizer(unit: .word)
        let stopWords: Set<String> = [
            "the", "and", "for", "that", "this", "with", "you", "are", "was", "were", "have", "has",
            "had", "but", "not", "they", "from", "your", "what", "when", "where", "which", "about",
            "into", "just", "like", "know", "really", "there", "their", "then", "than", "been",
            "will", "would", "could", "should", "can", "all", "one", "out", "our", "its", "it's",
            "in", "on", "at", "to", "of", "as", "by", "we", "he", "she", "it", "is", "be", "or", "so",
            "also", "very", "more", "some", "here", "today", "back", "using", "directly", "finally",
            "的", "了", "在", "是", "我", "有", "和", "就", "不", "人", "都", "一", "一个", "上", "也", "很", "到", "说", "要", "去", "你", "会", "着", "没有", "看", "好", "自己", "这"
        ]

        func extractKeywords(from text: String) -> [String] {
            tokenizer.string = text
            var words: [String] = []
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                let tok = String(text[range]).lowercased().trimmingCharacters(in: .punctuationCharacters)
                if tok.count >= 2 && !stopWords.contains(tok) {
                    words.append(tok)
                }
                return true
            }
            return words
        }

        var entries: [TimedEntry] = []
        entries.reserveCapacity(rawLines.count)
        var termFreq: [String: Int] = [:]

        for (idx, line) in rawLines.enumerated() {
            var ts: String?
            var body = line
            if let tsRegex {
                let ns = NSRange(line.startIndex..<line.endIndex, in: line)
                if let m = tsRegex.firstMatch(in: line, range: ns),
                   let rTS = Range(m.range(at: 1), in: line),
                   let rBody = Range(m.range(at: 2), in: line) {
                    ts = String(line[rTS])
                    body = String(line[rBody])
                }
            }
            let toks = extractKeywords(from: body)
            for t in toks {
                termFreq[t, default: 0] += 1
            }
            entries.append(TimedEntry(timestamp: ts, text: body, tokens: toks, index: idx))
        }

        // Optional user focus terms receive 2.5x salience boost
        let focusTerms = Set(extractKeywords(from: request.customInstruction ?? ""))

        let totalEntries = max(1, entries.count)
        let scored: [(entry: TimedEntry, score: Double)] = entries.map { entry in
            let uniqueToks = Set(entry.tokens)
            var s = 0.0
            for tok in uniqueToks {
                let tf = Double(termFreq[tok] ?? 1)
                let boost = focusTerms.contains(tok) ? 2.5 : 1.0
                s += (1.0 + log(tf)) * boost
            }
            // Normalize gently by length so medium-information lines win over ultra-short fillers
            let norm = sqrt(Double(max(2, entry.tokens.count)))
            let posBoost: Double = (entry.index == 0 || entry.index == totalEntries - 1) ? 1.15 : 1.0
            return (entry, (s / norm) * posBoost)
        }

        let targetBullets: Int
        switch request.style {
        case .concise: targetBullets = min(5, max(2, entries.count))
        case .detailed: targetBullets = min(9, max(3, entries.count))
        case .studyNotes: targetBullets = min(7, max(3, entries.count))
        }

        let selected = scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.entry.index < rhs.entry.index
            }
            .prefix(targetBullets)
            .sorted { $0.entry.index < $1.entry.index }

        let topKeywords = termFreq
            .sorted { $0.value > $1.value }
            .prefix(8)
            .map(\.key)

        let overviewSentences = selected.prefix(3).map(\.entry.text).joined(separator: " ")

        var mdLines: [String] = []
        mdLines.append("**Overview**")
        mdLines.append(overviewSentences.isEmpty ? "Transcript analyzed locally." : overviewSentences)
        mdLines.append("")

        if !topKeywords.isEmpty {
            mdLines.append("**Detected Topics**")
            mdLines.append(topKeywords.joined(separator: " · "))
            mdLines.append("")
        }

        let sectionTitle: String = {
            switch request.style {
            case .concise: return "**Notable Moments**"
            case .detailed: return "**Timeline Highlights**"
            case .studyNotes: return "**Key Study Moments**"
            }
        }()
        mdLines.append(sectionTitle)
        for item in selected {
            if let ts = item.entry.timestamp {
                mdLines.append("- [\(ts)] \(item.entry.text)")
            } else {
                mdLines.append("- \(item.entry.text)")
            }
        }

        let markdown = mdLines.joined(separator: "\n")
        return VideoSummaryResult(
            provider: .appleIntelligence,
            modelName: "Apple NaturalLanguage (On-Device Local)",
            style: request.style,
            markdown: markdown,
            moments: extractMoments(fromMarkdown: markdown),
            transcriptLineCount: lineCount,
            transcriptCharacterCount: transcript.count,
            chunkCount: 1
        )
    }

    // MARK: - BYOK Cloud Providers (OpenAI, Gemini, Claude)

    private static func summarizeWithOpenAI(
        request: VideoSummaryRequest,
        transcript: String,
        lineCount: Int,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> VideoSummaryResult {
        let base = (request.customBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "https://api.openai.com/v1"
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let endpointStr = "\(trimmedBase)/chat/completions"
        guard let url = URL(string: endpointStr) else {
            throw VideoSummarizerError.invalidEndpoint(endpointStr)
        }

        let apiKey = request.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isLocalhost = (url.host == "localhost" || url.host == "127.0.0.1")
        guard !apiKey.isEmpty || isLocalhost else {
            throw VideoSummarizerError.missingAPIKey(.openAI)
        }

        onStatus?("Contacting OpenAI (\(request.modelName))…")
        let boundedTranscript = String(transcript.prefix(120_000))
        let userContent = buildUserPrompt(videoTitle: request.videoTitle, transcript: boundedTranscript, customInstruction: request.customInstruction)

        let payload: [String: Any] = [
            "model": request.modelName,
            "temperature": 0.3,
            "messages": [
                ["role": "system", "content": request.style.systemInstruction],
                ["role": "user", "content": userContent]
            ]
        ]

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 90
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            urlReq.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await executeJSONRequest(urlReq, provider: .openAI)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw VideoSummarizerError.malformedResponse(.openAI)
        }

        let markdown = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return VideoSummaryResult(
            provider: .openAI,
            modelName: request.modelName,
            style: request.style,
            markdown: markdown,
            moments: extractMoments(fromMarkdown: markdown),
            transcriptLineCount: lineCount,
            transcriptCharacterCount: transcript.count,
            chunkCount: 1
        )
    }

    private static func summarizeWithGemini(
        request: VideoSummaryRequest,
        transcript: String,
        lineCount: Int,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> VideoSummaryResult {
        let apiKey = request.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !apiKey.isEmpty else {
            throw VideoSummarizerError.missingAPIKey(.gemini)
        }

        let encodedModel = request.modelName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? request.modelName
        let endpointStr = "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent"
        guard let url = URL(string: endpointStr) else {
            throw VideoSummarizerError.invalidEndpoint(endpointStr)
        }

        onStatus?("Contacting Google Gemini (\(request.modelName))…")
        let boundedTranscript = String(transcript.prefix(180_000))
        let userContent = buildUserPrompt(videoTitle: request.videoTitle, transcript: boundedTranscript, customInstruction: request.customInstruction)

        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": request.style.systemInstruction]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": userContent]]
                ]
            ],
            "generationConfig": [
                "temperature": 0.3
            ]
        ]

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 90
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await executeJSONRequest(urlReq, provider: .gemini)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw VideoSummarizerError.malformedResponse(.gemini)
        }

        let joined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw VideoSummarizerError.malformedResponse(.gemini)
        }

        return VideoSummaryResult(
            provider: .gemini,
            modelName: request.modelName,
            style: request.style,
            markdown: joined,
            moments: extractMoments(fromMarkdown: joined),
            transcriptLineCount: lineCount,
            transcriptCharacterCount: transcript.count,
            chunkCount: 1
        )
    }

    private static func summarizeWithClaude(
        request: VideoSummaryRequest,
        transcript: String,
        lineCount: Int,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> VideoSummaryResult {
        let apiKey = request.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !apiKey.isEmpty else {
            throw VideoSummarizerError.missingAPIKey(.claude)
        }

        let endpointStr = "https://api.anthropic.com/v1/messages"
        guard let url = URL(string: endpointStr) else {
            throw VideoSummarizerError.invalidEndpoint(endpointStr)
        }

        onStatus?("Contacting Anthropic Claude (\(request.modelName))…")
        let boundedTranscript = String(transcript.prefix(150_000))
        let userContent = buildUserPrompt(videoTitle: request.videoTitle, transcript: boundedTranscript, customInstruction: request.customInstruction)

        let payload: [String: Any] = [
            "model": request.modelName,
            "max_tokens": 2048,
            "temperature": 0.3,
            "system": request.style.systemInstruction,
            "messages": [
                ["role": "user", "content": userContent]
            ]
        ]

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 90
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlReq.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await executeJSONRequest(urlReq, provider: .claude)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contentBlocks = json["content"] as? [[String: Any]] else {
            throw VideoSummarizerError.malformedResponse(.claude)
        }

        let joined = contentBlocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw VideoSummarizerError.malformedResponse(.claude)
        }

        return VideoSummaryResult(
            provider: .claude,
            modelName: request.modelName,
            style: request.style,
            markdown: joined,
            moments: extractMoments(fromMarkdown: joined),
            transcriptLineCount: lineCount,
            transcriptCharacterCount: transcript.count,
            chunkCount: 1
        )
    }

    // MARK: - Helpers

    private static func extraInstructionClause(_ custom: String?) -> String {
        guard let custom = custom?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty else {
            return ""
        }
        return "Additional user focus: \(custom)\n"
    }

    private static func buildUserPrompt(videoTitle: String, transcript: String, customInstruction: String?) -> String {
        """
        Video title: \(videoTitle)
        \(extraInstructionClause(customInstruction))
        Timed transcript:
        \(transcript)
        """
    }

    private static func executeJSONRequest(_ request: URLRequest, provider: AISummaryProvider) async throws -> Data {
        try Task.checkCancellation()
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VideoSummarizerError.malformedResponse(provider)
        }
        guard (200...299).contains(http.statusCode) else {
            let errBody = extractAPIErrorMessage(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw VideoSummarizerError.httpError(provider: provider, statusCode: http.statusCode, detail: errBody)
        }
        return data
    }

    private static func extractAPIErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? String(text!.prefix(220)) : nil
        }
        if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
            return msg
        }
        if let msg = json["message"] as? String {
            return msg
        }
        return nil
    }
}

import Foundation
import PlaybackCore

/// A timed piece of transcribed speech (word, phrase, or sentence) emitted by Apple `SpeechAnalyzer`.
public struct TimedTranscriptSegment: Sendable, Hashable {
    public let start: MediaTime
    public let end: MediaTime
    public let text: String

    public init(start: MediaTime, end: MediaTime, text: String) {
        self.start = start
        self.end = max(start, end)
        self.text = text
    }
}

/// A formatted cinema-style subtitle cue ready for UTF-8 `.srt` export and `libmpv` playback.
public struct GeneratedSubtitleCue: Sendable, Hashable {
    public let index: Int
    public let start: MediaTime
    public let end: MediaTime
    public let text: String

    public init(index: Int, start: MediaTime, end: MediaTime, text: String) {
        self.index = index
        self.start = start
        self.end = end
        self.text = text
    }
}

/// Pure Swift formatter that groups timed transcript segments into readable 1–2 line `.srt` cues
/// with non-overlapping monotonic timestamps.
public enum SRTSubtitleFormatter {
    public static let maxLineCharacters = 42
    public static let maxCueCharacters = 84
    public static let maxCueDuration = MediaTime(milliseconds: 5_500)
    public static let pauseBreakThreshold = MediaTime(milliseconds: 700)
    public static let minCueDuration = MediaTime(milliseconds: 600)

    /// Packs raw timed words or phrases into clean, readable subtitle cues.
    public static func buildCues(from rawSegments: [TimedTranscriptSegment]) -> [GeneratedSubtitleCue] {
        let cleaned = rawSegments
            .compactMap { seg -> TimedTranscriptSegment? in
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return TimedTranscriptSegment(start: seg.start, end: max(seg.start, seg.end), text: trimmed)
            }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.end < rhs.end
            }

        guard !cleaned.isEmpty else { return [] }

        var grouped: [(start: MediaTime, end: MediaTime, tokens: [String])] = []

        for seg in cleaned {
            if let last = grouped.last {
                let currentText = joinTokens(last.tokens)
                let candidateText = joinTokens(last.tokens + [seg.text])
                let gap = MediaTime(microseconds: seg.start.microseconds - last.end.microseconds)
                let combinedDuration = MediaTime(microseconds: max(last.end.microseconds, seg.end.microseconds) - last.start.microseconds)

                let endsSentence = currentText.hasSuffix(".") || currentText.hasSuffix("?") || currentText.hasSuffix("!")
                let shouldBreak =
                    endsSentence ||
                    gap >= pauseBreakThreshold ||
                    candidateText.count > maxCueCharacters ||
                    combinedDuration > maxCueDuration

                if !shouldBreak {
                    grouped[grouped.count - 1].end = max(last.end, seg.end)
                    grouped[grouped.count - 1].tokens.append(seg.text)
                    continue
                }
            }
            grouped.append((start: seg.start, end: seg.end, tokens: [seg.text]))
        }

        // Convert groups into wrapped, monotonic, non-overlapping cues.
        var cues: [GeneratedSubtitleCue] = []
        cues.reserveCapacity(grouped.count)

        for i in 0..<grouped.count {
            let group = grouped[i]
            let start = group.start
            var end = max(group.end, start + minCueDuration)
            if i + 1 < grouped.count {
                let nextStart = grouped[i + 1].start
                if nextStart > start && end > nextStart {
                    end = MediaTime(microseconds: max(start.microseconds + 100_000, nextStart.microseconds - 20_000))
                }
            }
            let wrapped = wrapToTwoLines(joinTokens(group.tokens), maxPerLine: maxLineCharacters)
            cues.append(GeneratedSubtitleCue(
                index: i + 1,
                start: start,
                end: end,
                text: wrapped
            ))
        }

        return cues
    }

    /// Serializes cues to a standard UTF-8 SubRip (`.srt`) string.
    public static func renderSRT(cues: [GeneratedSubtitleCue]) -> String {
        var lines: [String] = []
        lines.reserveCapacity(cues.count * 4)
        for cue in cues {
            lines.append("\(cue.index)")
            lines.append("\(formatSRTTimestamp(cue.start)) --> \(formatSRTTimestamp(cue.end))")
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public static func formatSRTTimestamp(_ time: MediaTime) -> String {
        let clampedMs = max(0, time.microseconds / 1_000)
        let hours = clampedMs / 3_600_000
        let minutes = (clampedMs % 3_600_000) / 60_000
        let seconds = (clampedMs % 60_000) / 1_000
        let millis = clampedMs % 1_000
        return String(
            format: "%02lld:%02lld:%02lld,%03lld",
            locale: Locale(identifier: "en_US_POSIX"),
            hours, minutes, seconds, millis
        )
    }

    private static func joinTokens(_ tokens: [String]) -> String {
        var result = ""
        for token in tokens {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else if isLeadingPunctuation(trimmed) {
                result += trimmed
            } else {
                result += " " + trimmed
            }
        }
        return result
    }

    private static func isLeadingPunctuation(_ token: String) -> Bool {
        guard let first = token.first else { return false }
        return [",", ".", "!", "?", ";", ":", "'", "’"].contains(first)
    }

    private static func wrapToTwoLines(_ text: String, maxPerLine: Int) -> String {
        guard text.count > maxPerLine else { return text }
        let words = text.split(separator: " ").map(String.init)
        guard words.count > 1 else { return text }

        // Find split point closest to the middle that keeps line 1 <= maxPerLine.
        let half = text.count / 2
        var bestSplit = 1
        var bestScore = Int.max
        var runningLen = 0

        for i in 0..<(words.count - 1) {
            runningLen += (i == 0 ? 0 : 1) + words[i].count
            let remainderLen = text.count - runningLen - 1
            let overflowPenalty = (runningLen > maxPerLine ? 100 : 0) + (remainderLen > maxPerLine ? 100 : 0)
            let balanceScore = abs(runningLen - half) + overflowPenalty
            if balanceScore < bestScore {
                bestScore = balanceScore
                bestSplit = i + 1
            }
        }

        let line1 = words[0..<bestSplit].joined(separator: " ")
        let line2 = words[bestSplit..<words.count].joined(separator: " ")
        return "\(line1)\n\(line2)"
    }
}

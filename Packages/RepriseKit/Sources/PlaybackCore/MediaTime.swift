/// Media timestamp or duration represented in integer microseconds.
/// All replay and timing comparisons in `PlaybackCore` use integer microseconds
/// to avoid floating-point drift across seeks and speed changes.
public struct MediaTime: Sendable, Hashable, Comparable, Codable {
    public let microseconds: Int64

    public static let zero = MediaTime(microseconds: 0)

    public init(microseconds: Int64) {
        self.microseconds = microseconds
    }

    public init(milliseconds: Int64) {
        self.microseconds = milliseconds * 1_000
    }

    public init(seconds: Double) {
        guard seconds.isFinite else {
            self.microseconds = 0
            return
        }
        let scaled = seconds * 1_000_000.0
        if scaled >= Double(Int64.max) {
            self.microseconds = Int64.max
        } else if scaled <= Double(Int64.min) {
            self.microseconds = Int64.min
        } else {
            self.microseconds = Int64(scaled.rounded())
        }
    }

    public var seconds: Double {
        Double(microseconds) / 1_000_000.0
    }

    public var milliseconds: Int64 {
        microseconds / 1_000
    }

    public static func < (lhs: MediaTime, rhs: MediaTime) -> Bool {
        lhs.microseconds < rhs.microseconds
    }

    public static func + (lhs: MediaTime, rhs: MediaTime) -> MediaTime {
        MediaTime(microseconds: lhs.microseconds &+ rhs.microseconds)
    }

    public static func - (lhs: MediaTime, rhs: MediaTime) -> MediaTime {
        MediaTime(microseconds: lhs.microseconds &- rhs.microseconds)
    }

    public func clamped(min lower: MediaTime = .zero, max upper: MediaTime? = nil) -> MediaTime {
        var value = Swift.max(microseconds, lower.microseconds)
        if let upper {
            value = Swift.min(value, upper.microseconds)
        }
        return MediaTime(microseconds: value)
    }

    /// Formats as `M:SS` or `H:MM:SS` for the transport bar and recent-lines sidebar.
    public var displayTimestamp: String {
        let clampedUs = Swift.max(0, microseconds)
        let totalSeconds = clampedUs / 1_000_000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return "\(hours):\(twoDigits(minutes)):\(twoDigits(secs))"
        } else {
            return "\(minutes):\(twoDigits(secs))"
        }
    }

    /// Formats with millisecond precision (`MM:SS.mmm`) for diagnostics and tests.
    public var preciseTimestamp: String {
        let sign = microseconds < 0 ? "-" : ""
        let absUs = microseconds < 0 ? -microseconds : microseconds
        let totalSeconds = absUs / 1_000_000
        let millis = (absUs % 1_000_000) / 1_000
        let minutes = totalSeconds / 60
        let secs = totalSeconds % 60
        return "\(sign)\(twoDigits(minutes)):\(twoDigits(secs)).\(threeDigits(millis))"
    }

    private func twoDigits(_ value: Int64) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    private func threeDigits(_ value: Int64) -> String {
        if value < 10 { return "00\(value)" }
        if value < 100 { return "0\(value)" }
        return "\(value)"
    }
}

extension String {
    var trimmedWhitespace: String {
        var start = startIndex
        var end = endIndex
        while start < end, self[start].isWhitespace || self[start].isNewline {
            start = index(after: start)
        }
        while end > start {
            let prev = index(before: end)
            if self[prev].isWhitespace || self[prev].isNewline {
                end = prev
            } else {
                break
            }
        }
        return String(self[start..<end])
    }
}

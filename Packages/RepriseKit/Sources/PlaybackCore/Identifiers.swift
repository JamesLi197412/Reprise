/// Monotonic identifier for a loaded media session.
/// Prevents late replies, seeks, or recovery actions from affecting a newer file.
public struct SessionID: Sendable, Hashable, Codable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let none = SessionID(rawValue: 0)

    public func next() -> SessionID {
        SessionID(rawValue: rawValue &+ 1)
    }
}

/// Monotonic identifier for a single replay request/lifecycle.
public struct ReplayID: Sendable, Hashable, Codable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let none = ReplayID(rawValue: 0)

    public func next() -> ReplayID {
        ReplayID(rawValue: rawValue &+ 1)
    }
}

/// Monotonic request identifier used to match asynchronous engine command replies.
public struct RequestID: Sendable, Hashable, Codable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let none = RequestID(rawValue: 0)

    public func next() -> RequestID {
        RequestID(rawValue: rawValue &+ 1)
    }
}

/// Increments whenever the selected audio/subtitle track or track delay changes,
/// invalidating stale cue history and speech evidence.
public struct TrackRevision: Sendable, Hashable, Codable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let initial = TrackRevision(rawValue: 0)

    public func next() -> TrackRevision {
        TrackRevision(rawValue: rawValue &+ 1)
    }
}

/// Read-only content fingerprint used to associate local history/resume metadata with a file.
public struct MediaFingerprint: Sendable, Hashable, Codable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

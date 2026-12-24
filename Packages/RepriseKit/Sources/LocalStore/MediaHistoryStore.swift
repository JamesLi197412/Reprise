import Foundation
import PlaybackCore

/// Derived viewing record stored separately from original media files in Application Support.
public struct MediaHistoryRecord: Sendable, Hashable, Identifiable, Codable {
    public var id: String { fingerprint.rawValue }
    public let fingerprint: MediaFingerprint
    public var displayName: String
    public var bookmarkData: Data?
    public var fallbackPath: String?
    public var lastPosition: MediaTime?
    public var duration: MediaTime
    public var lastOpenedAt: Date
    public var rememberedAudioTrack: StableTrackDescriptor?
    public var rememberedSubtitleTrack: StableTrackDescriptor?

    public init(
        fingerprint: MediaFingerprint,
        displayName: String,
        bookmarkData: Data? = nil,
        fallbackPath: String? = nil,
        lastPosition: MediaTime? = nil,
        duration: MediaTime = .zero,
        lastOpenedAt: Date = Date(),
        rememberedAudioTrack: StableTrackDescriptor? = nil,
        rememberedSubtitleTrack: StableTrackDescriptor? = nil
    ) {
        self.fingerprint = fingerprint
        self.displayName = displayName
        self.bookmarkData = bookmarkData
        self.fallbackPath = fallbackPath
        self.lastPosition = lastPosition
        self.duration = duration
        self.lastOpenedAt = lastOpenedAt
        self.rememberedAudioTrack = rememberedAudioTrack
        self.rememberedSubtitleTrack = rememberedSubtitleTrack
    }
}

/// App-local store for recent items, security-scoped bookmarks, resume positions, and stable track choices.
/// Enforces Private Session, 15-second edge skipping, and Clear History rules (Page 13).
public actor MediaHistoryStore {
    /// Spec Page 13: Skip saving resume positions within the first or last 15 seconds.
    public static let edgeSkipMargin = MediaTime(milliseconds: 15_000)
    public static let maxRecentItems = 20

    private let storeURL: URL
    private var records: [String: MediaHistoryRecord] = [:]
    private var privateSessionEnabled: Bool

    public init(baseDirectory: URL? = nil, privateSessionEnabled: Bool = false) {
        let dir: URL
        if let baseDirectory {
            dir = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = appSupport.appendingPathComponent("Reprise", isDirectory: true)
        }
        self.storeURL = dir.appendingPathComponent("history.json", isDirectory: false)
        self.privateSessionEnabled = privateSessionEnabled
        self.records = Self.loadRecords(from: self.storeURL)
    }

    public func setPrivateSession(_ enabled: Bool) {
        privateSessionEnabled = enabled
    }

    public func isPrivateSessionEnabled() -> Bool {
        privateSessionEnabled
    }

    /// Returns recent items sorted most-recent-first, or empty when Private Session is active.
    public func recentItems() -> [MediaHistoryRecord] {
        guard !privateSessionEnabled else { return [] }
        return records.values
            .sorted { $0.lastOpenedAt > $1.lastOpenedAt }
            .prefix(Self.maxRecentItems)
            .map { $0 }
    }

    /// Looks up a previously saved record by fingerprint (returns nil during Private Session).
    public func record(for fingerprint: MediaFingerprint) -> MediaHistoryRecord? {
        guard !privateSessionEnabled else { return nil }
        return records[fingerprint.rawValue]
    }

    /// Records a file open (creates or updates bookmark and timestamp) unless Private Session is active.
    public func recordOpen(
        fingerprint: MediaFingerprint,
        displayName: String,
        bookmarkData: Data?,
        fallbackPath: String?,
        now: Date = Date()
    ) {
        guard !privateSessionEnabled else { return }
        if var existing = records[fingerprint.rawValue] {
            existing.displayName = displayName
            if let bookmarkData { existing.bookmarkData = bookmarkData }
            if let fallbackPath { existing.fallbackPath = fallbackPath }
            existing.lastOpenedAt = now
            records[fingerprint.rawValue] = existing
        } else {
            records[fingerprint.rawValue] = MediaHistoryRecord(
                fingerprint: fingerprint,
                displayName: displayName,
                bookmarkData: bookmarkData,
                fallbackPath: fallbackPath,
                lastOpenedAt: now
            )
        }
        trimAndPersist()
    }

    /// Updates saved resume progress respecting the 15-second start/end edge skip rule.
    public func saveProgress(
        fingerprint: MediaFingerprint,
        position: MediaTime,
        duration: MediaTime
    ) {
        guard !privateSessionEnabled else { return }
        guard var existing = records[fingerprint.rawValue] else { return }

        existing.duration = duration
        let withinStartEdge = position < Self.edgeSkipMargin
        let withinEndEdge = duration > .zero && (duration.microseconds - position.microseconds) < Self.edgeSkipMargin.microseconds

        if withinStartEdge || withinEndEdge {
            existing.lastPosition = nil
        } else {
            existing.lastPosition = position
        }
        records[fingerprint.rawValue] = existing
        trimAndPersist()
    }

    /// Persists stable cross-session track descriptions (never runtime `aid`/`sid`).
    public func saveTrackPreferences(
        fingerprint: MediaFingerprint,
        audioTrack: StableTrackDescriptor?,
        subtitleTrack: StableTrackDescriptor?
    ) {
        guard !privateSessionEnabled else { return }
        guard var existing = records[fingerprint.rawValue] else { return }
        existing.rememberedAudioTrack = audioTrack
        existing.rememberedSubtitleTrack = subtitleTrack
        records[fingerprint.rawValue] = existing
        trimAndPersist()
    }

    public func updateBookmark(fingerprint: MediaFingerprint, bookmarkData: Data) {
        guard !privateSessionEnabled else { return }
        guard var existing = records[fingerprint.rawValue] else { return }
        existing.bookmarkData = bookmarkData
        records[fingerprint.rawValue] = existing
        trimAndPersist()
    }

    /// Removes all saved bookmarks, track choices, positions, and history records.
    /// Does not revoke any currently open file's active security-scoped lease.
    public func clearHistory() {
        records.removeAll()
        try? FileManager.default.removeItem(at: storeURL)
    }

    /// Synchronously deletes any persisted `history.json` file on disk.
    /// Safe to invoke during synchronous `applicationWillTerminate` shutdown or startup cleanup.
    public static func purgePersistedHistoryOnDisk(baseDirectory: URL? = nil) {
        let dir: URL
        if let baseDirectory {
            dir = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = appSupport.appendingPathComponent("Reprise", isDirectory: true)
        }
        let url = dir.appendingPathComponent("history.json", isDirectory: false)
        try? FileManager.default.removeItem(at: url)
    }

    private func trimAndPersist() {
        if records.count > Self.maxRecentItems {
            let sorted = records.values.sorted { $0.lastOpenedAt > $1.lastOpenedAt }
            let kept = sorted.prefix(Self.maxRecentItems)
            records = Dictionary(uniqueKeysWithValues: kept.map { ($0.fingerprint.rawValue, $0) })
        }
        do {
            let dir = storeURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Array(records.values))
            try data.write(to: storeURL, options: [.atomic])
        } catch {
            // Non-fatal persistence failure; playback remains uninterrupted.
        }
    }

    private static func loadRecords(from url: URL) -> [String: MediaHistoryRecord] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([MediaHistoryRecord].self, from: data) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: decoded.map { ($0.fingerprint.rawValue, $0) })
    }
}

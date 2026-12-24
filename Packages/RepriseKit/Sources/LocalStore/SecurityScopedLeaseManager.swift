import Foundation
import PlaybackCore

public struct ResolvedBookmark: Sendable {
    public let url: URL
    public let renewedBookmarkData: Data?

    public init(url: URL, renewedBookmarkData: Data?) {
        self.url = url
        self.renewedBookmarkData = renewedBookmarkData
    }
}

/// Manages balanced macOS App Sandbox security-scoped resource leases across the playback engine
/// and background speech analysis worker. Leases are released last on close, and survive Clear History.
public final class SecurityScopedLeaseManager: @unchecked Sendable {
    private struct ActiveLease {
        let url: URL
        let didStartAccessing: Bool
    }

    private let lock = NSLock()
    private var leasesBySession: [SessionID: [ActiveLease]] = [:]

    public init() {}

    /// Creates a read-only app-scoped security-scoped bookmark for a user-selected file URL.
    public func createBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Resolves a saved security-scoped bookmark and renews it if stale.
    public func resolveBookmark(_ data: Data) -> ResolvedBookmark? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        var renewed: Data?
        if isStale {
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            renewed = createBookmark(for: url)
        }
        return ResolvedBookmark(url: url, renewedBookmarkData: renewed)
    }

    /// Acquires a balanced security-scoped lease tied to `sessionID`.
    /// Call `release(sessionID:)` only after engine teardown and analysis cancellation complete.
    public func acquire(url: URL, for sessionID: SessionID) {
        let started = url.startAccessingSecurityScopedResource()
        lock.lock()
        defer { lock.unlock() }
        leasesBySession[sessionID, default: []].append(
            ActiveLease(url: url, didStartAccessing: started)
        )
    }

    /// Releases every security-scoped resource acquired for `sessionID`.
    public func release(sessionID: SessionID) {
        lock.lock()
        let leases = leasesBySession.removeValue(forKey: sessionID) ?? []
        lock.unlock()

        for lease in leases where lease.didStartAccessing {
            lease.url.stopAccessingSecurityScopedResource()
        }
    }

    /// Releases all active leases (called on application termination after engine shutdown).
    public func releaseAll() {
        lock.lock()
        let all = leasesBySession
        leasesBySession.removeAll()
        lock.unlock()

        for leases in all.values {
            for lease in leases where lease.didStartAccessing {
                lease.url.stopAccessingSecurityScopedResource()
            }
        }
    }

    public var activeLeaseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return leasesBySession.values.reduce(0) { $0 + $1.count }
    }
}

/// Redacts local media paths and subtitle/caption content before writing diagnostics (Page 17).
public enum DiagnosticRedactor {
    public static func redact(_ text: String) -> String {
        var result = text
        // Redact absolute POSIX paths (/Users/..., /Volumes/..., /tmp/..., /var/...)
        if let pathRegex = try? NSRegularExpression(
            pattern: #"/(?:Users|Volumes|private|tmp|var|Library)/[^\s"'<>|]+"#,
            options: []
        ) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = pathRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "<redacted-path>"
            )
        }
        // Redact quoted caption snippets if labelled with caption/sub-text markers.
        if let captionRegex = try? NSRegularExpression(
            pattern: #"(?:sub-text|caption|cue)\s*[:=]\s*"[^"]*""#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = captionRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "caption=\"<redacted>\""
            )
        }
        // Redact common cloud AI API key formats (OpenAI, Anthropic, Google Gemini) if ever present.
        if let keyRegex = try? NSRegularExpression(
            pattern: #"(?:sk-ant-[A-Za-z0-9_\-]{12,}|sk-[A-Za-z0-9_\-]{16,}|AIza[0-9A-Za-z_\-]{20,})"#,
            options: []
        ) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = keyRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "<redacted-api-key>"
            )
        }
        return result
    }
}

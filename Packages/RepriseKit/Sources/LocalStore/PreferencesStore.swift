import Foundation
import PlaybackCore

/// Persists `UserPreferences` in `UserDefaults`.
/// Temporary replay overrides are never written here.
public final class PreferencesStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()

    public init(
        defaults: UserDefaults = .standard,
        storageKey: String = "com.jamesli.Reprise.userPreferences.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    public func load() -> UserPreferences {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: storageKey) else {
            return UserPreferences()
        }
        do {
            return try JSONDecoder().decode(UserPreferences.self, from: data)
        } catch {
            return UserPreferences()
        }
    }

    public func save(_ preferences: UserPreferences) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

import Foundation
import Security

/// Cloud AI providers supported for optional BYOK (Bring Your Own Key) video summarization.
public enum CloudAIKeyProvider: String, CaseIterable, Sendable, Hashable, Codable {
    case openAI = "openai"
    case gemini = "gemini"
    case claude = "claude"

    public var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .gemini: return "Google Gemini"
        case .claude: return "Anthropic Claude"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAI: return "gpt-4.1-mini"
        case .gemini: return "gemini-2.5-flash"
        case .claude: return "claude-sonnet-4-5"
        }
    }

    public var keyPlaceholder: String {
        switch self {
        case .openAI: return "sk-..."
        case .gemini: return "AIza..."
        case .claude: return "sk-ant-..."
        }
    }
}

/// Secure macOS Keychain storage for BYOK cloud AI API keys.
/// Keys are stored strictly in the user's Login Keychain (never in `UserDefaults`, files, or diagnostic logs).
public final class APIKeyStore: @unchecked Sendable {
    public static let shared = APIKeyStore()

    private let service: String
    private let lock = NSLock()

    public init(service: String = "com.jamesli.Reprise.aiKeys") {
        self.service = service
    }

    @discardableResult
    public func save(apiKey: String, for provider: CloudAIKeyProvider) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return deleteUnlocked(for: provider)
        }

        _ = deleteUnlocked(for: provider)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    public func load(for provider: CloudAIKeyProvider) -> String? {
        lock.lock()
        defer { lock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func hasKey(for provider: CloudAIKeyProvider) -> Bool {
        guard let key = load(for: provider) else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    public func delete(for provider: CloudAIKeyProvider) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return deleteUnlocked(for: provider)
    }

    private func deleteUnlocked(for provider: CloudAIKeyProvider) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

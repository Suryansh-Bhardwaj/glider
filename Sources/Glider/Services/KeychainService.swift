import Foundation
import Security

/// Supported OpenAI-compatible provider presets for Glider's reasoning backend.
/// All presets route through the single shared OpenAI-compatible client flow; API keys
/// are stored exclusively in the macOS Keychain via `KeychainService`.
enum APIProviderPreset: String, CaseIterable, Identifiable, Sendable, Codable {
    case localSplash
    case ollama
    case lmStudio
    case openAI
    case anthropic
    case gemini
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localSplash: return "Local Splash / Qwen4"
        case .ollama: return "Ollama (Local)"
        case .lmStudio: return "LM Studio (Local)"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        case .custom: return "Custom OpenAI-Compatible"
        }
    }

    var shortLabel: String {
        switch self {
        case .localSplash: return "Splash"
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        case .custom: return "Custom"
        }
    }

    var isLocal: Bool {
        switch self {
        case .localSplash, .ollama, .lmStudio:
            return true
        case .openAI, .anthropic, .gemini, .custom:
            return false
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .openAI, .anthropic, .gemini:
            return true
        case .localSplash, .ollama, .lmStudio, .custom:
            return false
        }
    }

    var defaultBaseURLString: String {
        var components = URLComponents()
        switch self {
        case .localSplash:
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = 8000
            components.path = "/v1"
        case .ollama:
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = 11434
            components.path = "/v1"
        case .lmStudio:
            components.scheme = "http"
            components.host = "127.0.0.1"
            components.port = 1234
            components.path = "/v1"
        case .openAI:
            components.scheme = "https"
            components.host = "api.openai.com"
            components.path = "/v1"
        case .anthropic:
            components.scheme = "https"
            components.host = "api.anthropic.com"
            components.path = "/v1"
        case .gemini:
            components.scheme = "https"
            components.host = "generativelanguage.googleapis.com"
            components.path = "/v1beta/openai"
        case .custom:
            return ""
        }
        return components.string ?? ""
    }

    var defaultModelID: String {
        switch self {
        case .localSplash, .ollama, .lmStudio, .custom:
            return ""
        case .openAI:
            return "gpt-4o-mini"
        case .anthropic:
            return "claude-sonnet-4-20250514"
        case .gemini:
            return "gemini-2.5-flash"
        }
    }

    var keychainAccount: String {
        "preset.\(rawValue)"
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .openAI: return "sk-… (stored in macOS Keychain)"
        case .anthropic: return "sk-ant-… (stored in macOS Keychain)"
        case .gemini: return "AIza… (stored in macOS Keychain)"
        case .localSplash, .ollama, .lmStudio: return "Not required for local server"
        case .custom: return "Optional API key (stored in macOS Keychain)"
        }
    }

    /// Infers the matching preset from an existing base URL string.
    static func infer(from baseURLString: String) -> APIProviderPreset {
        let normalized = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let url = URL(string: normalized), let host = url.host?.lowercased() else {
            return .custom
        }
        if host == "127.0.0.1" || host == "localhost" {
            switch url.port {
            case 8000, nil: return .localSplash
            case 11434: return .ollama
            case 1234: return .lmStudio
            default: return .custom
            }
        }
        if host.contains("openai.com") { return .openAI }
        if host.contains("anthropic.com") { return .anthropic }
        if host.contains("generativelanguage.googleapis.com") { return .gemini }
        return .custom
    }
}

/// Secure macOS Keychain wrapper for API keys. Never persists secrets to UserDefaults or disk files.
enum KeychainService {
    private static let service = "com.suryansh.glider.api-keys"

    @discardableResult
    static func saveAPIKey(_ apiKey: String, for preset: APIProviderPreset) -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return deleteAPIKey(for: preset)
        }
        guard let data = trimmed.data(using: .utf8) else { return false }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: preset.keychainAccount
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecAttrLabel as String] = "Glider API Key (\(preset.displayName))"
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                GliderLogger.shared.error("Keychain", "Failed to add API key for \(preset.rawValue): OSStatus \(addStatus)")
            }
            return addStatus == errSecSuccess
        }

        GliderLogger.shared.error("Keychain", "Failed to update API key for \(preset.rawValue): OSStatus \(updateStatus)")
        return false
    }

    static func loadAPIKey(for preset: APIProviderPreset) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: preset.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else {
            return ""
        }
        return key
    }

    static func hasAPIKey(for preset: APIProviderPreset) -> Bool {
        !loadAPIKey(for: preset).isEmpty
    }

    @discardableResult
    static func deleteAPIKey(for preset: APIProviderPreset) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: preset.keychainAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// One-time migration: moves any legacy plaintext `glider.backendAPIKey` from UserDefaults into
    /// Keychain for the inferred preset, and scrubs the UserDefaults key unconditionally.
    static func migrateLegacyUserDefaultsKeyIfNeeded(
        defaults: UserDefaults = .standard,
        legacyKey: String = "glider.backendAPIKey",
        targetPreset: APIProviderPreset
    ) {
        if let legacy = defaults.string(forKey: legacyKey) {
            let trimmed = legacy.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !hasAPIKey(for: targetPreset) {
                _ = saveAPIKey(trimmed, for: targetPreset)
                GliderLogger.shared.info("Keychain", "Migrated legacy API key to macOS Keychain for preset '\(targetPreset.rawValue)'.")
            }
            defaults.removeObject(forKey: legacyKey)
        }
    }
}

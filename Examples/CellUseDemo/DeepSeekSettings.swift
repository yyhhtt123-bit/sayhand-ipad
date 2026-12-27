import Foundation
import Observation
import Security

/// DeepSeek API key in the Keychain (same pattern as GlideAccount's
/// SessionVault). The key never touches UserDefaults or logs.
struct DeepSeekKeyVault {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.wan.sayhandipad") + ".deepseek",
         kSecAttrAccount as String: "apiKey"]
    }

    enum KeyReadResult {
        case found(String)
        case notSaved
        /// Keychain error, e.g. errSecInteractionNotAllowed while locked
        /// (the key is WhenUnlockedThisDeviceOnly). Distinct from notSaved
        /// so the UI can say “可能锁屏” instead of silently dropping speech.
        case unavailable(OSStatus)
    }

    func readResult() -> KeyReadResult {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let key = String(data: data, encoding: .utf8),
                  !key.isEmpty else { return .unavailable(status) }
            return .found(key)
        case errSecItemNotFound:
            return .notSaved
        default:
            return .unavailable(status)
        }
    }

    func read() -> String? {
        if case .found(let key) = readResult() { return key }
        return nil
    }

    func write(_ key: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, v in v } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw DeepSeekSettingsError.keychain
        }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DeepSeekSettingsError.keychain
        }
    }
}

enum DeepSeekSettingsError: Error {
    case keychain
    case invalidBaseURL

    var chineseMessage: String {
        switch self {
        case .keychain: "无法保存 API Key，请解锁 iPad 后重试。"
        case .invalidBaseURL: "Base URL 无效：必须使用 https（本机 localhost 除外），例如 https://api.deepseek.com。"
        }
    }
}

/// Endpoint construction shared by ASR and vision. The configured base URL
/// may carry a trailing slash and/or a `/v1` suffix; both are stripped so
/// `https://api.deepseek.com`, `.../v1` and `.../v1/` all resolve the same.
/// A proxy path prefix (e.g. `https://proxy.example.com/deepseek`) is kept.
enum DeepSeekEndpoints {
    static let defaultBaseURL = "https://api.deepseek.com"
    static let defaultModel = "deepseek-flash"

    static func root(_ baseURL: String) -> String? {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix("/v1") { value.removeLast(3) }
        while value.hasSuffix("/") { value.removeLast() }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return nil }
        // The API key travels in the Authorization header: HTTPS only,
        // except loopback for a local proxy during development.
        let isLoopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && isLoopback) else { return nil }
        return value
    }

    static func asrURL(baseURL: String) -> URL? {
        root(baseURL).flatMap { URL(string: $0 + "/v1/tools/asr") }
    }

    /// Strict function calling lives under /beta; the plain route is the
    /// fallback when beta rejects the request shape.
    static func betaResponsesURL(baseURL: String) -> URL? {
        root(baseURL).flatMap { URL(string: $0 + "/beta/responses") }
    }

    static func responsesURL(baseURL: String) -> URL? {
        root(baseURL).flatMap { URL(string: $0 + "/responses") }
    }
}

/// Non-secret settings (model, base URL) in UserDefaults; the API key only
/// ever lives in the Keychain and is read on demand.
@MainActor @Observable
final class DeepSeekSettings {
    private let vault = DeepSeekKeyVault()
    private static let modelKey = "deepseek.model"
    private static let baseURLKey = "deepseek.baseURL"

    private(set) var model: String
    private(set) var baseURL: String
    private(set) var hasKey: Bool

    init() {
        let defaults = UserDefaults.standard
        let storedModel = defaults.string(forKey: Self.modelKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        model = (storedModel?.isEmpty == false) ? storedModel! : DeepSeekEndpoints.defaultModel
        let storedBase = defaults.string(forKey: Self.baseURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        baseURL = (storedBase?.isEmpty == false) ? storedBase! : DeepSeekEndpoints.defaultBaseURL
        hasKey = vault.read() != nil
    }

    func currentKey() -> String? { vault.read() }

    func currentKeyResult() -> DeepSeekKeyVault.KeyReadResult { vault.readResult() }

    /// `key` empty means "keep the saved key" so the settings sheet never
    /// has to display the existing secret.
    func save(key: String, model: String, baseURL: String) throws {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = trimmedBase.isEmpty ? DeepSeekEndpoints.defaultBaseURL : trimmedBase
        guard DeepSeekEndpoints.root(effectiveBase) != nil else {
            throw DeepSeekSettingsError.invalidBaseURL
        }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            try vault.write(trimmedKey)
            hasKey = true
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? DeepSeekEndpoints.defaultModel : trimmedModel
        self.baseURL = effectiveBase
        UserDefaults.standard.set(self.model, forKey: Self.modelKey)
        UserDefaults.standard.set(self.baseURL, forKey: Self.baseURLKey)
    }

    func clearKey() throws {
        try vault.clear()
        hasKey = false
    }
}

import CellUse
import Foundation
import Observation
import Security

/// DeepSeek API key in the Keychain (same pattern as GlideAccount's
/// SessionVault). The key never touches UserDefaults or logs.
struct DeepSeekKeyVault {
    /// Keychain account per credential. The original DeepSeek key keeps
    /// account "apiKey" so existing installs keep their saved key.
    let account: String
    init(account: String = "apiKey") { self.account = account }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.wan.sayhandipad") + ".deepseek",
         kSecAttrAccount as String: account]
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
    static let defaultBaseURL = BrainProviderKind.deepseek.defaultBaseURL
    static let defaultModel = BrainProviderKind.deepseek.defaultModel
    static func root(_ baseURL: String) -> String? { BrainEndpoints.root(baseURL) }
    static func asrURL(baseURL: String) -> URL? { BrainEndpoints.asrURL(baseURL: baseURL) }
    static func betaResponsesURL(baseURL: String) -> URL? {
        BrainEndpoints.responsesURL(provider: .deepseek, baseURL: baseURL)
    }
    static func responsesURL(baseURL: String) -> URL? {
        BrainEndpoints.fallbackResponsesURL(provider: .deepseek, baseURL: baseURL)
    }
}

/// Non-secret settings (provider, model, base URL, effort) in
/// UserDefaults; API keys only ever live in the Keychain, one account
/// per provider plus a separate ASR key. ASR always uses DeepSeek:
/// when no dedicated ASR key is saved it falls back to the DeepSeek
/// provider key, so existing installs need no re-entry.
@MainActor @Observable
final class DeepSeekSettings {
    struct Config: Equatable {
        var model: String
        var baseURL: String
        var reasoningEffort: String
    }

    private(set) var provider: BrainProviderKind
    private(set) var configs: [BrainProviderKind: Config]
    private(set) var hasKeys: [BrainProviderKind: Bool]
    private(set) var hasASRKey: Bool
    /// Double-send race toggle; nil = provider default (on DeepSeek,
    /// off KEY RUO/custom). Stored once user flips it.
    private(set) var doubleSendOverride: Bool?
    var doubleSend: Bool { doubleSendOverride ?? (provider == .deepseek) }
    /// System TTS voice replies (free, on-device). Default on.
    private(set) var ttsEnabled: Bool

    private static func vault(for provider: BrainProviderKind) -> DeepSeekKeyVault {
        // DeepSeek keeps the legacy account so saved keys survive.
        DeepSeekKeyVault(account: provider == .deepseek ? "apiKey" : "apiKey.\(provider.rawValue)")
    }
    private static var asrVault: DeepSeekKeyVault { DeepSeekKeyVault(account: "apiKey.asr") }

    init() {
        let defaults = UserDefaults.standard
        provider = BrainProviderKind(rawValue: defaults.string(forKey: "brain.provider") ?? "")
            ?? .deepseek
        var loadedConfigs: [BrainProviderKind: Config] = [:]
        var loadedKeys: [BrainProviderKind: Bool] = [:]
        for kind in BrainProviderKind.allCases {
            // Legacy single-provider keys seed the DeepSeek config.
            let legacyModel = kind == .deepseek ? defaults.string(forKey: "deepseek.model") : nil
            let legacyBase = kind == .deepseek ? defaults.string(forKey: "deepseek.baseURL") : nil
            func stored(_ field: String, legacy: String?, fallback: String) -> String {
                let value = (defaults.string(forKey: "brain.\(kind.rawValue).\(field)") ?? legacy)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (value?.isEmpty == false) ? value! : fallback
            }
            loadedConfigs[kind] = Config(
                model: stored("model", legacy: legacyModel, fallback: kind.defaultModel),
                baseURL: stored("baseURL", legacy: legacyBase, fallback: kind.defaultBaseURL),
                reasoningEffort: stored("effort", legacy: nil,
                                        fallback: kind.defaultReasoningEffort))
            loadedKeys[kind] = Self.vault(for: kind).read() != nil
        }
        configs = loadedConfigs
        hasKeys = loadedKeys
        hasASRKey = Self.asrVault.read() != nil
        doubleSendOverride = defaults.object(forKey: "brain.doubleSend") as? Bool
        ttsEnabled = defaults.object(forKey: "brain.tts.v2") as? Bool ?? false
    }

    var config: Config { configs[provider] ?? Config(model: provider.defaultModel,
        baseURL: provider.defaultBaseURL, reasoningEffort: provider.defaultReasoningEffort) }
    // Legacy accessors (DeepSeek config) for ASR base URL etc.
    var model: String { config.model }
    var baseURL: String { config.baseURL }
    var hasKey: Bool { hasKeys[provider] ?? false }
    var deepSeekBaseURL: String { configs[.deepseek]?.baseURL ?? BrainProviderKind.deepseek.defaultBaseURL }

    func brainKeyResult() -> DeepSeekKeyVault.KeyReadResult {
        Self.vault(for: provider).readResult()
    }
    func currentKeyResult() -> DeepSeekKeyVault.KeyReadResult { brainKeyResult() }
    func currentKey() -> String? { Self.vault(for: provider).read() }

    /// ASR key: dedicated field when saved, else the DeepSeek key.
    func asrKeyResult() -> DeepSeekKeyVault.KeyReadResult {
        if hasASRKey { return Self.asrVault.readResult() }
        return Self.vault(for: .deepseek).readResult()
    }

    /// Empty key fields mean "keep the saved key" so the settings sheet
    /// never displays existing secrets.
    func save(provider newProvider: BrainProviderKind, key: String, model: String,
              baseURL: String, reasoningEffort: String, asrKey: String,
              doubleSend: Bool? = nil, ttsEnabled: Bool? = nil) throws {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = trimmedBase.isEmpty ? newProvider.defaultBaseURL : trimmedBase
        guard BrainEndpoints.normalizedBase(effectiveBase) != nil else {
            throw DeepSeekSettingsError.invalidBaseURL
        }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            try Self.vault(for: newProvider).write(trimmedKey)
            hasKeys[newProvider] = true
        }
        let trimmedASR = asrKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedASR.isEmpty {
            try Self.asrVault.write(trimmedASR)
            hasASRKey = true
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        configs[newProvider] = Config(
            model: trimmedModel.isEmpty ? newProvider.defaultModel : trimmedModel,
            baseURL: effectiveBase,
            reasoningEffort: reasoningEffort.isEmpty
                ? newProvider.defaultReasoningEffort : reasoningEffort)
        provider = newProvider
        if let ttsEnabled {
            self.ttsEnabled = ttsEnabled
            UserDefaults.standard.set(ttsEnabled, forKey: "brain.tts.v2")
        }
        if let doubleSend {
            doubleSendOverride = doubleSend
            UserDefaults.standard.set(doubleSend, forKey: "brain.doubleSend")
        }
        let defaults = UserDefaults.standard
        defaults.set(provider.rawValue, forKey: "brain.provider")
        for (kind, cfg) in configs {
            defaults.set(cfg.model, forKey: "brain.\(kind.rawValue).model")
            defaults.set(cfg.baseURL, forKey: "brain.\(kind.rawValue).baseURL")
            defaults.set(cfg.reasoningEffort, forKey: "brain.\(kind.rawValue).effort")
        }
    }

    func clearKey(for kind: BrainProviderKind) throws {
        try Self.vault(for: kind).clear()
        hasKeys[kind] = false
    }
    func clearASRKey() throws {
        try Self.asrVault.clear()
        hasASRKey = false
    }
    func clearKey() throws { try clearKey(for: provider) }
}

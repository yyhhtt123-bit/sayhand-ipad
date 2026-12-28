import Foundation

/// Which model API drives the agent ("brain"). DeepSeek is the original
/// path; KEY RUO / custom speak standard OpenAI Responses so a GPT model
/// (e.g. gpt-6.3-astra) can be the vision brain without a ChatGPT login.
/// Speech recognition always stays on DeepSeek ASR (separate key).
public enum BrainProviderKind: String, CaseIterable, Sendable {
    case deepseek
    case keyruo
    case custom

    public var displayName: String {
        switch self {
        case .deepseek: "DeepSeek 官方"
        case .keyruo: "KEY RUO（GPT）"
        case .custom: "自定义（OpenAI Responses）"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek: "https://api.deepseek.com"
        case .keyruo: "https://api.keyruo.com/v1"
        case .custom: "https://api.openai.com/v1"
        }
    }

    public var defaultModel: String {
        switch self {
        case .deepseek: "deepseek-flash"
        case .keyruo: "gpt-6.3-astra"
        case .custom: "gpt-6.3-astra"
        }
    }

    public var defaultReasoningEffort: String {
        // DeepSeek flash is fastest with reasoning off; GPT vision
        // grounding benefits from a little reasoning.
        self == .deepseek ? "none" : "low"
    }

    /// DeepSeek strict function calling lives under /beta/responses;
    /// OpenAI-style providers use the standard /v1/responses route.
    public var usesBetaResponses: Bool { self == .deepseek }
}

public enum BrainEndpoints {
    /// Validate + normalize a base URL. HTTPS only (key in header),
    /// loopback HTTP allowed for local proxies. Trailing slashes cut.
    public static func normalizedBase(_ baseURL: String) -> String? {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return nil }
        let isLoopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && isLoopback) else { return nil }
        return value
    }

    /// Root with any trailing /v1 removed (DeepSeek routes hang off root).
    public static func root(_ baseURL: String) -> String? {
        guard var value = normalizedBase(baseURL) else { return nil }
        if value.hasSuffix("/v1") { value.removeLast(3) }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    public static func responsesURL(provider: BrainProviderKind, baseURL: String) -> URL? {
        switch provider {
        case .deepseek:
            return root(baseURL).flatMap { URL(string: $0 + "/beta/responses") }
        case .keyruo, .custom:
            guard let base = normalizedBase(baseURL) else { return nil }
            // Accept both https://host/v1 and https://host forms.
            let path = base.hasSuffix("/v1") ? "/responses" : "/v1/responses"
            return URL(string: base + path)
        }
    }

    /// DeepSeek-only fallback when /beta rejects the request shape.
    public static func fallbackResponsesURL(provider: BrainProviderKind, baseURL: String) -> URL? {
        guard provider == .deepseek else { return nil }
        return root(baseURL).flatMap { URL(string: $0 + "/responses") }
    }

    public static func asrURL(baseURL: String) -> URL? {
        root(baseURL).flatMap { URL(string: $0 + "/v1/tools/asr") }
    }
}

/// Pure request/response shaping for the `act` tool, shared by providers
/// and unit-tested with mock JSON. No keys ever pass through here.
public enum BrainRequest {
    public static func actTool() -> [String: Any] {
        func variant(_ action: String, fields: [String: Any]) -> [String: Any] {
            var properties: [String: Any] = ["do": ["type": "string", "enum": [action]]]
            for (name, schema) in fields { properties[name] = schema }
            return [
                "type": "object",
                "additionalProperties": false,
                "required": ["do"] + fields.keys.sorted(),
                "properties": properties
            ]
        }
        let string: [String: Any] = ["type": "string"]
        let integer: [String: Any] = ["type": "integer"]
        let boolean: [String: Any] = ["type": "boolean"]
        let number: [String: Any] = ["type": "number"]
        let steps: [[String: Any]] = [
            variant("tap", fields: ["target": string, "small": boolean, "x": integer, "y": integer]),
            variant("swipe", fields: ["target": string, "from_x": integer, "from_y": integer,
                                      "to_x": integer, "to_y": integer]),
            variant("type", fields: ["text": string]),
            variant("home", fields: [:]),
            variant("open_app", fields: ["name": string]),
            variant("wait", fields: ["seconds": number]),
            variant("finish", fields: ["summary": string]),
            variant("ask_confirm", fields: ["what": string])
        ]
        return [
            "type": "function",
            "name": "act",
            "description": "在 iPad 上执行下一步操作，每次恰好一步。",
            "strict": true,
            "parameters": [
                "type": "object",
                "additionalProperties": false,
                "required": ["steps"],
                "properties": [
                    "steps": [
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 1,
                        "items": ["anyOf": steps]
                    ]
                ]
            ]
        ]
    }

    public static func body(provider: BrainProviderKind, model: String,
                            reasoningEffort: String, instructions: String,
                            taskText: String, imageJPEG: Data,
                            imageWidth: Int, imageHeight: Int) throws -> Data {
        // DeepSeek accepts detail "original"; OpenAI Responses uses
        // low/high/auto. Sending "original" to GPT risks a 400.
        let detail = provider == .deepseek ? "original" : "high"
        let content: [[String: Any]] = [
            ["type": "input_text", "text": taskText],
            ["type": "input_text",
             "text": "Screen now, \(imageWidth)x\(imageHeight) pixels:"],
            ["type": "input_image",
             "image_url": "data:image/jpeg;base64," + imageJPEG.base64EncodedString(),
             "detail": detail]
        ]
        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "reasoning": ["effort": reasoningEffort],
            "tool_choice": "required",
            "tools": [actTool()],
            "input": [["role": "user", "content": content]]
        ]
        if provider != .deepseek {
            body["parallel_tool_calls"] = false
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Extract the single `act` step from a Responses payload. Tolerates
    /// arguments as JSON string (standard) or inline object, and extra
    /// reasoning/message output items before the function call.
    public static func parseStep(_ data: Data) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = root["output"] as? [[String: Any]] else { return nil }
        for item in output where item["type"] as? String == "function_call"
            && item["name"] as? String == "act" {
            let parsed: [String: Any]?
            if let arguments = item["arguments"] as? String {
                parsed = try? JSONSerialization.jsonObject(
                    with: Data(arguments.utf8)) as? [String: Any]
            } else {
                parsed = item["arguments"] as? [String: Any]
            }
            if let steps = parsed?["steps"] as? [[String: Any]],
               let step = steps.first, step["do"] is String {
                return step
            }
        }
        return nil
    }

    /// Provider error message for the log (never contains our key).
    public static func errorMessage(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let error = root["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return message
        }
        if let message = root["message"] as? String, !message.isEmpty {
            return message
        }
        return nil
    }
}

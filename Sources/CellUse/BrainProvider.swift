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

/// LLM intent understanding for utterances the deterministic matcher
/// is not confident about. People name things differently and ASR
/// mishears; the model resolves colloquial names / homophones into a
/// structured intent. Text-only, one small request.
public enum ParsedIntent: Equatable, Sendable {
    case home(reason: String)
    case openApp(name: String, reason: String)
    case task(goal: String, reason: String)
    case stop(reason: String)
    case confirm(reason: String)
    case chat(reason: String)
    case unknown(reason: String)
}

public enum IntentRequest {
    public static func instructions(appNames: [String]) -> String {
        """
        你是 iPad 语音助手的意图理解器。用户说话随意、叫法各异，语音识别还可能听错字（同音字）。不要要求用户说得标准，你来理解他想干什么。
        判断意图，只调用 intent 工具一次：
        - home：想回桌面/主屏幕（包括只说「桌面」、听错成「番外桌面」等）
        - open_app：想打开某个 App，name 填 App 在 iPad 上的显示名。口语叫法要换算：相册->照片，浏览器->Safari，笔记->备忘录，闹钟->时钟，录音->语音备忘录，邮箱->邮件，威信->微信。常见 App 显示名参考：\(appNames.joined(separator: "、"))。不在列表里的也按你知道的显示名填。
        - task：需要在 App 内操作的多步任务（点菜单、发消息、搜索等），goal 用一句话复述清楚要做什么，保留原意。
        - stop：想停止当前任务。
        - confirm：确认执行刚才待确认的操作。
        - chat：不是指令，是闲聊、提问、打招呼，或问你屏幕上有什么/你是谁。
        - unknown：实在听不懂、信息不足需要反问。
        「打开桌面上的微信」是 open_app 微信，不是 home。reason 用几个字说明判断依据。
        """
    }

    public static func body(provider: BrainProviderKind, model: String,
                            transcript: String, appNames: [String]) throws -> Data {
        let tool: [String: Any] = [
            "type": "function", "name": "intent", "strict": true,
            "description": "输出理解到的用户意图",
            "parameters": [
                "type": "object", "additionalProperties": false,
                "required": ["kind", "name", "goal", "reason"],
                "properties": [
                    "kind": ["type": "string",
                             "enum": ["home", "open_app", "task", "stop", "confirm", "chat", "unknown"]],
                    "name": ["type": "string"],
                    "goal": ["type": "string"],
                    "reason": ["type": "string"],
                ],
            ],
        ]
        var body: [String: Any] = [
            "model": model,
            "instructions": instructions(appNames: appNames),
            "reasoning": ["effort": "none"],
            "tool_choice": "required",
            "tools": [tool],
            "input": [["role": "user",
                       "content": [["type": "input_text",
                                    "text": "用户说：「\(transcript)」"]]]],
        ]
        if provider != .deepseek { body["parallel_tool_calls"] = false }
        return try JSONSerialization.data(withJSONObject: body)
    }

    public static func parse(_ data: Data) -> ParsedIntent? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = root["output"] as? [[String: Any]] else { return nil }
        for item in output where item["type"] as? String == "function_call"
            && item["name"] as? String == "intent" {
            let parsed: [String: Any]?
            if let arguments = item["arguments"] as? String {
                parsed = try? JSONSerialization.jsonObject(
                    with: Data(arguments.utf8)) as? [String: Any]
            } else {
                parsed = item["arguments"] as? [String: Any]
            }
            guard let kind = parsed?["kind"] as? String else { continue }
            let name = parsed?["name"] as? String ?? ""
            let goal = parsed?["goal"] as? String ?? ""
            let reason = parsed?["reason"] as? String ?? ""
            switch kind {
            case "home": return .home(reason: reason)
            case "open_app":
                guard !name.isEmpty else { return .unknown(reason: reason) }
                return .openApp(name: NativeCommandMatcher.normalizedAppName(name),
                                reason: reason)
            case "task": return .task(goal: goal.isEmpty ? name : goal, reason: reason)
            case "stop": return .stop(reason: reason)
            case "confirm": return .confirm(reason: reason)
            case "chat": return .chat(reason: reason)
            default: return .unknown(reason: reason)
            }
        }
        return nil
    }
}


/// Conversational reply as pipi, a person living in the iPad.
/// Session history + optional current-screen image for awareness.
public enum ChatRequest {
    public static let persona = """
    你是皮皮（pipi），住在这台 iPad 里的人，实时看着屏幕，能动手操作，也能陪主人聊天。说话像真人：第一人称、自然、简短，一两句为主，不说教、不报流水账、不自称 AI 助手。主人叫 WAN，你可以叫他主人。没听清或不确定就直接问。附的图就是你此刻看到的实时画面（底部是 Dock 栏）：问屏幕/Dock/App 就照图答，看不清就说看不清哪部分。没附图时不许声称看到了屏幕，也不许编造没接通的能力。
    """

    public static func body(provider: BrainProviderKind, model: String,
                            history: [(role: String, text: String)],
                            screenJPEG: Data?) throws -> Data {
        var input: [[String: Any]] = history.map {
            ["role": $0.role, "content": [["type": "input_text", "text": $0.text]]]
        }
        if let screenJPEG, var last = input.last,
           var content = last["content"] as? [[String: Any]] {
            content.append(["type": "input_image",
                            "image_url": "data:image/jpeg;base64,"
                                + screenJPEG.base64EncodedString(),
                            "detail": provider == .deepseek ? "original" : "high"])
            last["content"] = content
            input[input.count - 1] = last
        }
        let body: [String: Any] = [
            "model": model,
            "instructions": persona,
            "reasoning": ["effort": "none"],
            "input": input,
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    public static func parseReply(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = root["output"] as? [[String: Any]] else { return nil }
        for item in output where item["type"] as? String == "message" {
            guard let content = item["content"] as? [[String: Any]] else { continue }
            for part in content {
                if let text = part["text"] as? String, !text.isEmpty { return text }
            }
        }
        return nil
    }
}

/// Clarification state: pipi asked a question, next utterance is the
/// answer, with expiry. Pure logic, unit-tested.
public struct ClarificationState: Equatable, Sendable {
    public var question: String
    public var context: String
    public var expiresAt: Date
    public init(question: String, context: String, now: Date = Date(),
                ttl: TimeInterval = 120) {
        self.question = question
        self.context = context
        self.expiresAt = now.addingTimeInterval(ttl)
    }
    public func isLive(now: Date = Date()) -> Bool { now < expiresAt }
    /// Combine the original context with the user's answer.
    public func resolvedGoal(answer: String) -> String {
        context.isEmpty ? answer : "\(context)（补充：\(answer)）"
    }
}

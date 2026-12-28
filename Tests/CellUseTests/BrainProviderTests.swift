import Foundation
import Testing
@testable import CellUse

@Test func brainEndpointsPerProvider() {
    #expect(BrainEndpoints.responsesURL(provider: .deepseek,
        baseURL: "https://api.deepseek.com")?.absoluteString
        == "https://api.deepseek.com/beta/responses")
    #expect(BrainEndpoints.responsesURL(provider: .deepseek,
        baseURL: "https://api.deepseek.com/v1/")?.absoluteString
        == "https://api.deepseek.com/beta/responses")
    #expect(BrainEndpoints.fallbackResponsesURL(provider: .deepseek,
        baseURL: "https://api.deepseek.com")?.absoluteString
        == "https://api.deepseek.com/responses")
    #expect(BrainEndpoints.responsesURL(provider: .keyruo,
        baseURL: "https://api.keyruo.com/v1")?.absoluteString
        == "https://api.keyruo.com/v1/responses")
    #expect(BrainEndpoints.responsesURL(provider: .keyruo,
        baseURL: "https://api.keyruo.com")?.absoluteString
        == "https://api.keyruo.com/v1/responses")
    #expect(BrainEndpoints.fallbackResponsesURL(provider: .keyruo,
        baseURL: "https://api.keyruo.com/v1") == nil)
    #expect(BrainEndpoints.responsesURL(provider: .custom,
        baseURL: "http://example.com/v1") == nil)
    #expect(BrainEndpoints.asrURL(baseURL: "https://api.deepseek.com/v1")?.absoluteString
        == "https://api.deepseek.com/v1/tools/asr")
}

@Test func brainRequestBodyPerProvider() throws {
    let jpeg = Data([0xFF, 0xD8, 0xFF])
    for (provider, detail, effort) in [
        (BrainProviderKind.deepseek, "original", "none"),
        (BrainProviderKind.keyruo, "high", "low"),
    ] {
        let data = try BrainRequest.body(
            provider: provider, model: provider.defaultModel,
            reasoningEffort: effort, instructions: "inst",
            taskText: "任务：打开文件传输", imageJPEG: jpeg,
            imageWidth: 952, imageHeight: 1274)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["model"] as? String == provider.defaultModel)
        #expect((root["reasoning"] as? [String: Any])?["effort"] as? String == effort)
        let input = try #require(root["input"] as? [[String: Any]])
        let content = try #require(input.first?["content"] as? [[String: Any]])
        let image = try #require(content.last)
        #expect(image["type"] as? String == "input_image")
        #expect(image["detail"] as? String == detail)
        #expect((image["image_url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
        let tools = try #require(root["tools"] as? [[String: Any]])
        #expect(tools.first?["name"] as? String == "act")
        #expect(tools.first?["strict"] as? Bool == true)
        if provider == .keyruo {
            #expect(root["parallel_tool_calls"] as? Bool == false)
        }
    }
}

@Test func brainParseStepAndError() throws {
    let payload: [String: Any] = [
        "output": [
            ["type": "reasoning", "summary": []],
            ["type": "function_call", "name": "act",
             "arguments": #"{"steps":[{"do":"tap","target":"文件传输助手","small":false,"x":100,"y":200}]}"#]
        ]
    ]
    let step = try #require(BrainRequest.parseStep(
        JSONSerialization.data(withJSONObject: payload)))
    #expect(step["do"] as? String == "tap")
    #expect(step["target"] as? String == "文件传输助手")

    let objectArgs: [String: Any] = ["output": [[
        "type": "function_call", "name": "act",
        "arguments": ["steps": [["do": "finish", "summary": "完成"]]]
    ]]]
    #expect(BrainRequest.parseStep(
        try JSONSerialization.data(withJSONObject: objectArgs))?["do"] as? String == "finish")

    #expect(BrainRequest.parseStep(Data("{}".utf8)) == nil)
    let error = try JSONSerialization.data(withJSONObject:
        ["error": ["message": "client_not_allowed", "code": "403"]])
    #expect(BrainRequest.errorMessage(error) == "client_not_allowed")
}

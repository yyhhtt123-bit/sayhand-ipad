import Testing
@testable import CellUse

@Test func fuzzyHomeMatching() {
    #expect(NativeCommandMatcher.match("返回桌面") == .home)
    #expect(NativeCommandMatcher.match("桌面") == .home)
    #expect(NativeCommandMatcher.match("主屏幕") == .home)
    #expect(NativeCommandMatcher.match("番外桌面") == .home)
    #expect(NativeCommandMatcher.match("反回桌面") == .home)
    #expect(NativeCommandMatcher.match("回桌面") == .home)
    #expect(NativeCommandMatcher.match("打开桌面") == .home)
    #expect(NativeCommandMatcher.match("请帮我返回桌面。") == .home)
}

@Test func homeFalsePositivesAvoided() {
    #expect(NativeCommandMatcher.match("打开桌面上的微信") == .openApp(name: "微信"))
    #expect(NativeCommandMatcher.match("把文件放桌面上") == nil)
    #expect(NativeCommandMatcher.match("桌面上有什么") == nil)
}

@Test func fuzzyOpenAppMatching() {
    #expect(NativeCommandMatcher.match("打开微信") == .openApp(name: "微信"))
    #expect(NativeCommandMatcher.match("威信") == .openApp(name: "微信"))
    #expect(NativeCommandMatcher.match("打开威信") == .openApp(name: "微信"))
    #expect(NativeCommandMatcher.match("开启抖音") == .openApp(name: "抖音"))
    #expect(NativeCommandMatcher.match("进设置") == .openApp(name: "设置"))
    #expect(NativeCommandMatcher.match("打开射置") == .openApp(name: "设置"))
}

@Test func commonAppAliases() {
    #expect(NativeCommandMatcher.match("打开相册") == .openApp(name: "照片"))
    #expect(NativeCommandMatcher.match("相册") == .openApp(name: "照片"))
    #expect(NativeCommandMatcher.match("打开相机") == .openApp(name: "相机"))
    #expect(NativeCommandMatcher.match("打开浏览器") == .openApp(name: "Safari"))
    #expect(NativeCommandMatcher.match("打开笔记") == .openApp(name: "备忘录"))
    #expect(NativeCommandMatcher.match("打开文件") == .openApp(name: "文件"))
    #expect(NativeCommandMatcher.match("打开闹钟") == .openApp(name: "时钟"))
    #expect(NativeCommandMatcher.match("打开录音") == .openApp(name: "语音备忘录"))
    #expect(NativeCommandMatcher.match("打开邮箱") == .openApp(name: "邮件"))
    #expect(NativeCommandMatcher.match("打开电话") == .openApp(name: "FaceTime通话"))
    #expect(NativeCommandMatcher.match("打开B站") == .openApp(name: "哔哩哔哩"))
}

import Foundation

@Test func intentParseMock() {
    func payload(_ args: String) -> Data {
        Data("""
        {"output":[{"type":"function_call","name":"intent","arguments":\(args.debugDescription)}]}
        """.utf8)
    }
    #expect(IntentRequest.parse(payload(
        #"{"kind":"home","name":"","goal":"","reason":"番外是返回听错"}"#))
        == .home(reason: "番外是返回听错"))
    #expect(IntentRequest.parse(payload(
        #"{"kind":"open_app","name":"照片","goal":"","reason":"相册口语叫法"}"#))
        == .openApp(name: "照片", reason: "相册口语叫法"))
    #expect(IntentRequest.parse(payload(
        #"{"kind":"task","name":"","goal":"在微信里打开文件传输","reason":"多步"}"#))
        == .task(goal: "在微信里打开文件传输", reason: "多步"))
    #expect(IntentRequest.parse(Data("{}".utf8)) == nil)
}

@Test func intentRequestBody() throws {
    let data = try IntentRequest.body(provider: .deepseek, model: "deepseek-flash",
                                      transcript: "番外桌面", appNames: ["照片", "微信"])
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(root["model"] as? String == "deepseek-flash")
    let tools = try #require(root["tools"] as? [[String: Any]])
    #expect(tools.first?["name"] as? String == "intent")
}

import Foundation
import Testing
@testable import CellUse

@Test func liveFrameStatsFpsAgeChange() {
    var stats = LiveFrameStats()
    let t0 = Date(timeIntervalSince1970: 1000)
    let dark = [UInt8](repeating: 10, count: 256)
    let bright = [UInt8](repeating: 200, count: 256)
    let c1 = stats.ingest(at: t0, fingerprint: dark); #expect(!c1)
    let c2 = stats.ingest(at: t0.addingTimeInterval(0.1), fingerprint: dark); #expect(!c2)
    let c3 = stats.ingest(at: t0.addingTimeInterval(0.2), fingerprint: bright); #expect(c3)
    #expect(stats.frameCount == 3)
    #expect(stats.isLive(now: t0.addingTimeInterval(0.5)))
    #expect(!stats.isLive(now: t0.addingTimeInterval(10)))
    #expect(stats.fps(now: t0.addingTimeInterval(0.2)) > 5)
    // Keyframe: first claim sends, identical screen does not re-send,
    // changed screen does.
    let first = stats.claimKeyframe(at: t0.addingTimeInterval(0.3)); #expect(first)
    let second = stats.claimKeyframe(at: t0.addingTimeInterval(0.4)); #expect(!second)
    stats.ingest(at: t0.addingTimeInterval(0.5), fingerprint: dark)
    let third = stats.claimKeyframe(at: t0.addingTimeInterval(0.6)); #expect(third)
}

@Test func screenQuestionDetection() {
    #expect(ScreenQuestion.refersToScreen("底部状态栏有哪些APP？"))
    #expect(ScreenQuestion.refersToScreen("你连接的有什么？"))
    #expect(ScreenQuestion.refersToScreen("屏幕上有什么"))
    #expect(ScreenQuestion.refersToScreen("Dock 里都有啥"))
    #expect(!ScreenQuestion.refersToScreen("今天天气怎么样"))
}

@Test func intentGuardMentionVsCommand() {
    #expect(IntentGuard.classify("你告诉我应该打开什么") == .chat)
    #expect(IntentGuard.classify("打开微信") == .command)
    #expect(IntentGuard.classify("我想打开相册看图片") == .command)
    #expect(IntentGuard.classify("打开微信会不会被封号") == .chat)
    #expect(IntentGuard.classify("打开什么好") == .chat)
    #expect(IntentGuard.classify("如果打开抖音会怎样") == .chat)
    #expect(IntentGuard.classify("返回桌面") == .command)
}

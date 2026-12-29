import Foundation

/// Mentioning a command is not giving one. Questions, hypotheticals and
/// quoted speech about opening something are conversation; only clear
/// imperative intent executes. Ambiguous mentions ask first.
public enum IntentGuard {
    public enum Verdict: Equatable, Sendable {
        case command      // clear imperative, proceed
        case chat         // question / hypothetical / mention
        case ambiguous    // ask 你是让我打开吗？
    }

    private static let questionMarkers = [
        "应该打开什么", "打开什么", "打开哪个好", "打开什么好", "要不要打开",
        "会不会", "是不是", "如果", "假如", "要是", "为什么", "怎么打开",
        "能不能打开", "可以打开吗", "打开吗", "告诉我", "你觉得", "建议",
        "应该", "什么好", "哪个好",
    ]

    public static func classify(_ raw: String) -> Verdict {
        let s = raw.lowercased().filter { !$0.isWhitespace }
        guard !s.isEmpty else { return .chat }
        // Clear desire/imperative with a concrete target executes even
        // in a longer sentence: 我想打开相册看图片 / 帮我打开微信.
        let desirePrefixes = ["我想打开", "我要打开", "帮我打开", "请打开",
                              "麻烦打开", "给我打开", "想打开", "要打开"]
        if desirePrefixes.contains(where: { s.contains($0) }),
           !s.contains("什么"), !s.contains("会不会"), !s.contains("如果") {
            return .command
        }
        let mentionsOpen = s.contains("打开") || s.contains("开启") || s.contains("启动")
        if mentionsOpen, questionMarkers.contains(where: { s.contains($0) }) {
            return .chat
        }
        if NativeCommandMatcher.match(raw) != nil { return .command }
        if s.hasSuffix("吗") || s.hasSuffix("么") || s.contains("？") || s.contains("?") {
            return mentionsOpen ? .chat : .chat
        }
        // Bare mention without a clear target/verb structure: ask.
        if mentionsOpen, s.count > 12 { return .ambiguous }
        return .command
    }
}

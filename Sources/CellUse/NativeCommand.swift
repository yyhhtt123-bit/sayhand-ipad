import Foundation

/// Deterministic native commands (home / open app) recognized locally
/// from a voice transcript, no model call. Matching is deliberately
/// forgiving for short commands — ASR mishearings like 「番外桌面」
/// for 「返回桌面」 and bare 「桌面」 must work — while longer
/// sentences that merely mention the desktop (「打开桌面上的微信」,
/// 「把文件放桌面上」) must NOT trigger home.
public enum NativeCommand: Equatable, Sendable {
    case home
    case openApp(name: String)

    public var logDescription: String {
        switch self {
        case .home: return "返回桌面"
        case .openApp(let name): return "打开「\(name)」"
        }
    }
}

public enum NativeCommandMatcher {
    /// Strip whitespace, punctuation and spoken fillers.
    static func cleaned(_ raw: String) -> String {
        var s = raw.lowercased().filter {
            !$0.isWhitespace && !"，。！？、,.!?~～·…:：;；\"'“”‘’()（）".contains($0)
        }
        for filler in ["请帮我", "麻烦你", "帮我", "请", "麻烦", "那个", "嗯", "啊", "吧", "啦", "一下"] {
            if s.hasPrefix(filler) { s = String(s.dropFirst(filler.count)) }
            if s.hasSuffix(filler) { s = String(s.dropLast(filler.count)) }
        }
        return s
    }

    /// Levenshtein distance over characters (short strings only).
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1,
                             prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    // MARK: Home

    private static let homeTargets = ["桌面", "主屏幕", "主页", "首页", "home", "homescreen"]
    /// Prefixes (incl. common ASR mishearings of 返回/回到) that may
    /// precede a home target in a short command.
    private static let homePrefixes = [
        "返回", "回到", "回", "去", "到", "打开", "退出到", "退出", "切到", "切换到",
        "番外", "反回", "返会", "饭回", "回道", "归回", "退回", "返", "backto",
    ]

    public static func isHomeGoal(_ goal: String) -> Bool {
        let s = cleaned(goal)
        guard !s.isEmpty, s.count <= 8 else { return false }
        if homeTargets.contains(s) { return true }
        for target in homeTargets {
            if s.hasSuffix(target) {
                let prefix = String(s.dropLast(target.count))
                if homePrefixes.contains(prefix) { return true }
                // One-edit tolerance on the prefix for short commands,
                // e.g. 番回桌面 / 反桌面.
                if prefix.count <= 2,
                   homePrefixes.contains(where: { editDistance(prefix, $0) <= 1 }) {
                    return true
                }
            }
        }
        // Whole-phrase one-edit tolerance: 番外桌面 vs 返回桌面.
        let phrases = ["返回桌面", "回到桌面", "返回主屏幕", "回到主屏幕", "返回首页"]
        return phrases.contains { editDistance(s, $0) <= 1 }
    }

    // MARK: Open app

    /// Spoken name / ASR homophone -> installed display name.
    public static let appAliases: [String: String] = [
        // System apps (iPad display names)
        "相册": "照片", "照片": "照片", "相片": "照片", "图库": "照片", "photos": "照片",
        "相机": "相机", "拍照": "相机", "照相": "相机", "camera": "相机",
        "浏览器": "Safari", "safari": "Safari",
        "备忘录": "备忘录", "笔记": "备忘录", "记事本": "备忘录", "notes": "备忘录",
        "文件": "文件", "文件管理": "文件", "files": "文件",
        "音乐": "音乐", "music": "音乐",
        "视频": "TV", "电视": "TV", "tv": "TV",
        "设置": "设置", "射置": "设置", "设定": "设置", "settings": "设置",
        "地图": "地图", "高德": "高德地图", "高德地图": "高德地图", "maps": "地图",
        "天气": "天气", "weather": "天气",
        "时钟": "时钟", "闹钟": "时钟", "clock": "时钟",
        "日历": "日历", "calendar": "日历",
        "提醒事项": "提醒事项", "提醒": "提醒事项",
        "计算器": "计算器",
        "录音": "语音备忘录", "语音备忘录": "语音备忘录",
        "邮件": "邮件", "邮箱": "邮件", "mail": "邮件",
        "信息": "信息", "短信": "信息", "imessage": "信息",
        "电话": "FaceTime通话", "facetime": "FaceTime通话",
        "应用商店": "App Store", "商店": "App Store", "appstore": "App Store",
        "图书": "图书", "播客": "播客", "查找": "查找", "快捷指令": "快捷指令",
        "健康": "健康", "钱包": "钱包", "通讯录": "通讯录", "联系人": "通讯录",
        // Common third-party + ASR homophones
        "微信": "微信", "威信": "微信", "围信": "微信", "wechat": "微信", "weixin": "微信",
        "抖音": "抖音", "抖银": "抖音", "douyin": "抖音", "tiktok": "抖音",
        "b站": "哔哩哔哩", "哔哩哔哩": "哔哩哔哩", "bilibili": "哔哩哔哩",
        "小红书": "小红书", "xiaohongshu": "小红书", "rednote": "小红书",
        "淘宝": "淘宝", "taobao": "淘宝",
        "京东": "京东", "jd": "京东",
        "支付宝": "支付宝", "alipay": "支付宝",
        "qq": "QQ", "快手": "快手", "kuaishou": "快手",
        "微博": "微博", "weibo": "微博", "钉钉": "钉钉", "飞书": "飞书",
        "美团": "美团", "饿了么": "饿了么", "拼多多": "拼多多",
        "网易云": "网易云音乐", "网易云音乐": "网易云音乐", "百度": "百度",
    ]

    public static func normalizedAppName(_ raw: String) -> String {
        let s = cleaned(raw)
        if let hit = appAliases[s] { return hit }
        // One-edit tolerance against known aliases for short names,
        // e.g. 威新 -> 微信. Only when unambiguous.
        if s.count >= 2, s.count <= 6 {
            let near = Set(appAliases.filter { editDistance(s, $0.key) <= 1 }.values)
            if near.count == 1, let only = near.first { return only }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let openVerbs = ["打开", "开启", "启动", "进入", "进", "open", "launch"]

    /// "打开微信" / "进相册" / "威信" (bare known app name) -> display
    /// name. Only when the whole utterance is the open request; a
    /// longer sentence returns nil and goes to the model.
    public static func openAppGoalName(_ goal: String) -> String? {
        var s = cleaned(goal)
        guard !s.isEmpty, s.count <= 16 else { return nil }
        // Bare known app name, e.g. just 「微信」/「相册」.
        if let hit = appAliases[s] { return hit }
        for verb in openVerbs where s.hasPrefix(verb) {
            s = String(s.dropFirst(verb.count))
            for suffix in ["app", "应用", "软件"] where s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)); break
            }
            guard !s.isEmpty, s.count <= 12 else { return nil }
            // 「打开桌面上的微信」: name contains a location phrase,
            // not a plain app name — let the model handle it, but
            // still resolve a trailing known app if present.
            if s.contains("上的") || s.contains("里面") || s.contains("里边") {
                for (alias, display) in appAliases where s.hasSuffix(alias) {
                    return display
                }
                return nil
            }
            return normalizedAppName(s)
        }
        return nil
    }

    /// Full match with home checked after open-app so
    /// 「打开桌面上的微信」 opens WeChat, not home.
    public static func match(_ goal: String) -> NativeCommand? {
        if let name = openAppGoalName(goal) {
            // 「打开桌面」 is home, not an app named 桌面.
            if homeTargets.contains(cleaned(goal).replacingOccurrences(of: "打开", with: "")) {
                return .home
            }
            return .openApp(name: name)
        }
        if isHomeGoal(goal) { return .home }
        return nil
    }
}

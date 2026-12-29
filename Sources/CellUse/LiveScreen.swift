import Foundation

/// Continuous live-screen stream state. The paired session pushes frames
/// continuously during a call; locally pipi always sees the latest frame.
/// Only selected keyframes go to the cloud model (cost), never every frame.
public struct LiveFrameStats: Equatable, Sendable {
    public private(set) var frameCount = 0
    public private(set) var lastFrameAt: Date?
    public private(set) var lastChangeAt: Date?
    public private(set) var lastKeyframeAt: Date?
    private var recentTimestamps: [Date] = []
    private var lastFingerprint: [UInt8] = []
    private var lastKeyframeFingerprint: [UInt8] = []

    public init() {}

    /// Ingest one streamed frame. Returns true when the picture changed
    /// meaningfully versus the previous fingerprinted frame.
    @discardableResult
    public mutating func ingest(at now: Date, fingerprint: [UInt8]) -> Bool {
        frameCount += 1
        lastFrameAt = now
        recentTimestamps.append(now)
        recentTimestamps.removeAll { now.timeIntervalSince($0) > 2 }
        var changed = false
        if !fingerprint.isEmpty {
            if lastFingerprint.count == fingerprint.count {
                let diff = zip(fingerprint, lastFingerprint)
                    .reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                changed = Double(diff) / Double(fingerprint.count) > 4
            } else {
                changed = !lastFingerprint.isEmpty
            }
            if changed { lastChangeAt = now }
            lastFingerprint = fingerprint
        }
        return changed
    }

    public func fps(now: Date) -> Double {
        let window = recentTimestamps.filter { now.timeIntervalSince($0) <= 2 }
        guard window.count > 1, let first = window.first, let last = window.last,
              last > first else { return 0 }
        return Double(window.count - 1) / last.timeIntervalSince(first)
    }

    public func frameAge(now: Date) -> TimeInterval? {
        lastFrameAt.map { now.timeIntervalSince($0) }
    }

    public func isLive(now: Date, maxAge: TimeInterval = 3) -> Bool {
        guard let age = frameAge(now: now) else { return false }
        return age <= maxAge
    }

    /// Keyframe selection for cloud calls: send the latest frame when the
    /// picture changed since the last sent keyframe, or when the last
    /// keyframe is stale. Identical screens are not re-sent.
    public mutating func claimKeyframe(at now: Date, force: Bool = false) -> Bool {
        let changedSinceKeyframe: Bool
        if lastKeyframeFingerprint.count == lastFingerprint.count,
           !lastFingerprint.isEmpty {
            let diff = zip(lastFingerprint, lastKeyframeFingerprint)
                .reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            changedSinceKeyframe =
                Double(diff) / Double(lastFingerprint.count) > 4
        } else {
            changedSinceKeyframe = true
        }
        let stale = lastKeyframeAt.map { now.timeIntervalSince($0) > 5 } ?? true
        guard force || changedSinceKeyframe || stale else { return false }
        lastKeyframeAt = now
        lastKeyframeFingerprint = lastFingerprint
        return true
    }
}

/// Does this utterance refer to what's on screen? Broad on purpose:
/// dock / status bar / app questions must be answered from the live frame,
/// never with "I can't see a screenshot".
public enum ScreenQuestion {
    private static let markers = [
        "屏幕", "画面", "状态栏", "dock", "底部", "桌面上", "有什么", "有哪些",
        "看到", "看见", "显示", "打开了什么", "在干嘛", "这是什么", "这个",
        "连接的有什么", "装了什么", "app", "应用",
    ]
    public static func refersToScreen(_ text: String) -> Bool {
        let lower = text.lowercased()
        return markers.contains { lower.contains($0) }
    }
}

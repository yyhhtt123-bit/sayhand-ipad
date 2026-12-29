import Foundation

/// Energy-VAD thresholds with an adaptive noise floor.
///
/// Regression guard (build-20 "说话没反应"): the floor must reset with
/// the segmenter and must never climb so high that normal speech cannot
/// cross it. Earlier the floor survived resets and could adapt up to
/// 0.05, putting the start threshold at 0.175 RMS — louder than quiet
/// speech at arm's length, so utterances were silently never detected.
public struct VoiceActivityPolicy: Equatable, Sendable {
    public private(set) var noiseFloor: Float = 0.002

    public init() {}

    /// Speech must exceed this RMS to start a segment. Capped so a
    /// noisy room can never price out a normal voice.
    public var startThreshold: Float {
        min(max(noiseFloor * 3.5, 0.006), 0.045)
    }

    /// Below this RMS counts as silence once speaking.
    public var endThreshold: Float {
        min(max(noiseFloor * 2.0, 0.004), 0.03)
    }

    public mutating func reset() {
        noiseFloor = 0.002
    }

    /// Adapt on frames that are not speech. Falls fast toward a quieter
    /// room, rises slowly so speech itself cannot raise the floor.
    public mutating func adapt(rms: Float) {
        guard rms < startThreshold else { return }
        if rms < noiseFloor {
            noiseFloor = max(0.0005, noiseFloor * 0.9 + rms * 0.1)
        } else {
            noiseFloor = min(0.02, noiseFloor * 0.98 + rms * 0.02)
        }
    }

    public func isLoud(rms: Float) -> Bool { rms >= startThreshold }
    public func isAudible(rms: Float) -> Bool { rms >= endThreshold }
}

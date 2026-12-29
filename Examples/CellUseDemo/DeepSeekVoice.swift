import AVFoundation
import CellUse
import Foundation
import Observation

// MARK: - ASR client

/// DeepSeek speech recognition: one WAV file part, top-level `text` back.
/// Retries once on 5xx / 429 / network errors.
struct DeepSeekASRClient: Sendable {
    enum Failure: Error {
        case invalidBaseURL
        case http(Int)
        case invalidResponse

        var chineseMessage: String {
            switch self {
            case .invalidBaseURL:
                return "Base URL 无效，请在设置里检查。"
            case .invalidResponse:
                return "语音识别返回了无法解析的结果。"
            case .http(let code):
                switch code {
                case 401, 403: return "DeepSeek API Key 无效或无权限（\(code)），请检查设置。"
                case 402: return "DeepSeek 余额不足（402）。"
                case 429: return "DeepSeek 请求太频繁（429），稍后再说。"
                case 500...599: return "DeepSeek 服务器错误（\(code)），稍后再说。"
                default: return "语音识别失败（HTTP \(code)）。"
                }
            }
        }
    }

    /// `allowRetry` is false for short segments (likely “停”): retrying
    /// would delay a stop command more than it helps.
    func transcribe(wav: Data, key: String, baseURL: String,
                    allowRetry: Bool = true) async throws -> String {
        guard let url = DeepSeekEndpoints.asrURL(baseURL: baseURL) else {
            throw Failure.invalidBaseURL
        }
        var lastError: Error = Failure.invalidResponse
        let attempts = allowRetry ? 2 : 1
        for attempt in 0..<attempts {
            do {
                // First attempt 15 s; the single retry gets 10 s.
                return try await send(url: url, wav: wav, key: key,
                                      timeout: attempt == 0 ? 15 : 10)
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as Failure {
                lastError = failure
                if case .http(let code) = failure, code == 429 || (500...599).contains(code),
                   attempt + 1 < attempts {
                    try await Task.sleep(for: .milliseconds(600))
                    continue
                }
                throw failure
            } catch {
                lastError = error
                if attempt + 1 < attempts {
                    try await Task.sleep(for: .milliseconds(600))
                    continue
                }
                throw error
            }
        }
        throw lastError
    }

    private func send(url: URL, wav: Data, key: String, timeout: TimeInterval) async throws -> String {
        let boundary = "sayhand-" + UUID().uuidString
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        // NOTE (MVP): default URLSession redirect handling, as in DeepSeekAgent.
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http(status) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["text"] as? String else {
            throw Failure.invalidResponse
        }
        return text
    }
}

// MARK: - WAV

enum WAVEncoder {
    /// 24 kHz mono 16-bit PCM, the format the ASR endpoint expects.
    static func encode(samples: [Int16], sampleRate: Int = 24000) -> Data {
        var data = Data()
        data.reserveCapacity(44 + samples.count * 2)
        func appendASCII(_ string: String) { data.append(Data(string.utf8)) }
        func appendUInt32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func appendUInt16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let byteCount = UInt32(samples.count * 2)
        appendASCII("RIFF")
        appendUInt32(36 + byteCount)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32(16)
        appendUInt16(1) // PCM
        appendUInt16(1) // mono
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * 2)) // byte rate
        appendUInt16(2) // block align
        appendUInt16(16) // bits per sample
        appendASCII("data")
        appendUInt32(byteCount)
        for sample in samples {
            var little = sample.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        return data
    }
}

// MARK: - VAD segmenter (audio thread)

/// Energy VAD over 24 kHz mono samples. Called from the AVAudioEngine tap
/// thread; all state is behind one lock. Emits finished WAV segments.
final class VoiceSegmenter: @unchecked Sendable {
    struct Output {
        var segments: [Data] = []
        var speechStarted = false
        /// A started segment was discarded as too short. Every
        /// speechStarted must be matched by a segment or this, or the
        /// controller's isSpeaking state sticks.
        var speechDiscarded = false
        /// Throttled mic level (RMS) so the UI can show she is hearing.
        var level: Float?
    }

    private let lock = NSLock()
    private let targetRate = 24000.0
    private var policy = VoiceActivityPolicy()
    private var samplesSinceLevel = 0
    private(set) var lastProcessUptime: TimeInterval = 0
    private var preRoll: [Int16] = []
    private var segment: [Int16] = []
    private var speaking = false
    private var loudStreak = 0
    private var silenceSeconds = 0.0
    private var speechSeconds = 0.0
    private var peakRMS: Float = 0
    private var resamplePhase = 0.0
    private var previousSample: Float = 0

    private var startThreshold: Float { policy.startThreshold }
    private var endThreshold: Float { policy.endThreshold }

    func bufferAge() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastProcessUptime
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        preRoll.removeAll()
        segment.removeAll()
        speaking = false
        loudStreak = 0
        silenceSeconds = 0
        speechSeconds = 0
        peakRMS = 0
        resamplePhase = 0
        previousSample = 0
        policy.reset()
        samplesSinceLevel = 0
        lastProcessUptime = ProcessInfo.processInfo.systemUptime
    }

    /// `samples` are mono Float in [-1, 1] at `sampleRate`.
    func process(samples: [Float], sampleRate: Double) -> Output {
        lock.lock()
        defer { lock.unlock() }
        var output = Output()
        guard !samples.isEmpty, sampleRate > 0 else { return output }
        let chunk = resample(samples, from: sampleRate)
        guard !chunk.isEmpty else { return output }
        let duration = Double(chunk.count) / targetRate
        var sumSquares: Float = 0
        for sample in chunk {
            let value = Float(sample) / 32768
            sumSquares += value * value
        }
        let rms = sqrt(sumSquares / Float(chunk.count))
        lastProcessUptime = ProcessInfo.processInfo.systemUptime
        samplesSinceLevel += chunk.count
        if samplesSinceLevel >= Int(targetRate / 4) {
            samplesSinceLevel = 0
            output.level = rms
        }

        if !speaking {
            preRoll.append(contentsOf: chunk)
            let preRollCap = Int(0.3 * targetRate)
            if preRoll.count > preRollCap {
                preRoll.removeFirst(preRoll.count - preRollCap)
            }
            if rms >= startThreshold {
                loudStreak += 1
            } else {
                loudStreak = 0
                policy.adapt(rms: rms)
            }
            // Two consecutive loud tap buffers (~85 ms at 48 kHz) start a
            // segment; the pre-roll keeps the onset that triggered it.
            if loudStreak >= 2 {
                speaking = true
                output.speechStarted = true
                segment = preRoll
                preRoll.removeAll()
                speechSeconds = duration * Double(loudStreak)
                silenceSeconds = 0
                loudStreak = 0
                peakRMS = rms
            }
            return output
        }

        segment.append(contentsOf: chunk)
        peakRMS = max(peakRMS, rms)
        if rms >= endThreshold {
            speechSeconds += duration
            silenceSeconds = 0
        } else {
            silenceSeconds += duration
        }
        let segmentSeconds = Double(segment.count) / targetRate
        if segmentSeconds >= 30 {
            // Hard cut; keep listening as a fresh segment.
            output.segments.append(WAVEncoder.encode(samples: segment))
            segment.removeAll()
            speechSeconds = 0
            silenceSeconds = 0
            peakRMS = rms
        } else if silenceSeconds >= 0.75 {
            // Minimum segment 0.4 s overall, but only 0.15 s of actual
            // speech so a short command like “停” is not discarded while
            // clicks (two loud buffers, then silence) still are. A clearly
            // loud burst only needs 0.08 s: a shouted “停” is short.
            let minimumSpeech = peakRMS >= startThreshold * 2 ? 0.08 : 0.15
            if segmentSeconds >= 0.4 && speechSeconds >= minimumSpeech {
                // Trim trailing silence, keep a 0.15 s tail.
                let trim = Int(max(0, silenceSeconds - 0.15) * targetRate)
                let kept = trim > 0 && trim < segment.count
                    ? Array(segment.dropLast(trim)) : segment
                output.segments.append(WAVEncoder.encode(samples: kept))
            } else {
                output.speechDiscarded = true
            }
            segment.removeAll()
            speaking = false
            speechSeconds = 0
            silenceSeconds = 0
            loudStreak = 0
            peakRMS = 0
        }
        return output
    }

    private func resample(_ samples: [Float], from sampleRate: Double) -> [Int16] {
        func int16(_ value: Float) -> Int16 {
            Int16(max(-1, min(1, value)) * 32767)
        }
        if sampleRate == targetRate {
            previousSample = samples.last ?? previousSample
            return samples.map(int16)
        }
        let ratio = sampleRate / targetRate
        var result: [Int16] = []
        result.reserveCapacity(Int(Double(samples.count) / ratio) + 1)
        var position = resamplePhase
        while position < Double(samples.count) {
            let index = Int(position)
            let fraction = Float(position - Double(index))
            let current = index >= 0 ? samples[index] : previousSample
            let next = index + 1 < samples.count ? samples[index + 1] : current
            result.append(int16(current + (next - current) * fraction))
            position += ratio
        }
        resamplePhase = position - Double(samples.count)
        previousSample = samples.last ?? previousSample
        return result
    }
}

// MARK: - Continuous listener

enum VoiceEvent: Sendable {
    case segment(Data)
    case level(Float)
    case speechStarted
    case speechDiscarded
    case interrupted
    case resumed
    case failed(String)
}

/// Call-style microphone listener: once started it keeps listening in the
/// background (UIBackgroundModes audio) and yields one WAV per utterance.
/// No audio is written to disk.
@MainActor @Observable
final class DeepSeekVoiceListener {
    private(set) var isListening = false
    private(set) var isSpeaking = false
    private(set) var isPaused = false

    /// Driven by the call controller from speechStarted/segment events; the
    /// audio tap itself never touches main-actor state.
    func setSpeaking(_ speaking: Bool) { isSpeaking = speaking }

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let segmenter = VoiceSegmenter()
    @ObservationIgnored private var continuation: AsyncStream<VoiceEvent>.Continuation?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var watchdog: Task<Void, Never>?

    enum Failure: Error {
        case permissionDenied
        case muted
        case noMicrophone

        var chineseMessage: String {
            switch self {
            case .permissionDenied: "没有麦克风权限，请在系统设置里允许 Sayhand iPad 使用麦克风。"
            case .muted: "麦克风被静音了，请取消静音后重试。"
            case .noMicrophone: "找不到可用的麦克风。"
            }
        }
    }

    /// Starts listening and returns the event stream for this call.
    /// The caller must have requested record permission first.
    func start() throws -> AsyncStream<VoiceEvent> {
        stop()
        guard !AVAudioApplication.shared.isInputMuted else { throw Failure.muted }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try? session.setPreferredSampleRate(48000)
        try session.setActive(true)
        segmenter.reset()
        let (stream, continuation) = AsyncStream<VoiceEvent>.makeStream()
        self.continuation = continuation
        do {
            try installTapAndStart()
        } catch {
            continuation.finish()
            self.continuation = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
        isListening = true
        isPaused = false
        isSpeaking = false
        installObservers()
        startWatchdog()
        return stream
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        removeObservers()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        segmenter.reset()
        continuation?.finish()
        continuation = nil
        if isListening {
            try? AVAudioSession.sharedInstance()
                .setActive(false, options: .notifyOthersOnDeactivation)
        }
        isListening = false
        isSpeaking = false
        isPaused = false
    }

    private func installTapAndStart() throws {
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw Failure.noMicrophone
        }
        if tapInstalled {
            node.removeTap(onBus: 0)
            tapInstalled = false
        }
        let segmenter = self.segmenter
        let continuation = self.continuation
        node.installTap(onBus: 0, bufferSize: 2048, format: format,
                        block: Self.tapBlock(segmenter: segmenter, continuation: continuation))
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Don't leave a tap installed on a dead engine.
            node.removeTap(onBus: 0)
            tapInstalled = false
            throw error
        }
    }

    /// Built nonisolated (same pattern as MicrophoneCheck.meter) so the tap
    /// closure never inherits main-actor isolation: it runs on the audio
    /// thread and only touches the lock-guarded segmenter and the Sendable
    /// stream continuation. NOTE (deferred P1-2): mixing/downsampling/WAV
    /// encoding still happen on this thread; moving them to a worker queue
    /// is a larger refactor.
    nonisolated private static func tapBlock(
        segmenter: VoiceSegmenter,
        continuation: AsyncStream<VoiceEvent>.Continuation?
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            var mono = [Float](repeating: 0, count: frameCount)
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for index in 0..<frameCount {
                    mono[index] += samples[index] / Float(channelCount)
                }
            }
            let output = segmenter.process(samples: mono, sampleRate: buffer.format.sampleRate)
            if let level = output.level {
                continuation?.yield(.level(level))
            }
            if output.speechStarted {
                continuation?.yield(.speechStarted)
            }
            if output.speechDiscarded {
                continuation?.yield(.speechDiscarded)
            }
            for segment in output.segments {
                continuation?.yield(.segment(segment))
            }
        }
    }

    /// Returns true only when the engine is actually running again;
    /// `isPaused` is cleared here, after success, never before.
    @discardableResult
    private func restartEngine() -> Bool {
        guard isListening else { return false }
        engine.stop()
        segmenter.reset()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try installTapAndStart()
            isPaused = false
            isSpeaking = false
            continuation?.yield(.resumed)
            return true
        } catch {
            return false
        }
    }

    /// The mic is dead: tell the controller, then fully stop so
    /// isListening never claims we hear the user when we do not.
    private func stopAfterFailure(_ message: String) {
        continuation?.yield(.failed(message))
        stop()
    }

    /// If audio buffers stop arriving while we claim to listen (route
    /// change, engine stall), restart once; never sit silently deaf.
    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isListening, !self.isPaused else { continue }
                if self.segmenter.bufferAge() > 3 {
                    if !self.restartEngine() {
                        self.stopAfterFailure("麦克风没声音了，通话已结束。请回 App 重新开始通话。")
                        return
                    }
                }
            }
        }
    }

    private func installObservers() {
        removeObservers()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, self.isListening else { return }
                switch typeValue.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
                case .began:
                    self.isPaused = true
                    self.isSpeaking = false
                    self.engine.stop()
                    self.segmenter.reset()
                    self.continuation?.yield(.interrupted)
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if options.contains(.shouldResume), self.restartEngine() {
                        // restartEngine cleared isPaused only after success.
                    } else {
                        self.stopAfterFailure("音频被打断且未能自动恢复，通话已结束。请回 App 重新开始通话。")
                    }
                default:
                    break
                }
            }
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, !self.isPaused else { return }
                if !self.restartEngine() {
                    self.stopAfterFailure("麦克风重启失败，通话已结束。请回 App 重新开始通话。")
                }
            }
        })
    }

    private func removeObservers() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }
}

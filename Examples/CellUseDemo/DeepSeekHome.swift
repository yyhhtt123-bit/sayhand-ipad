import AVFoundation
import CellUse
import Observation
import SwiftUI
import UserNotifications

/// Call-style voice control: tap 开始通话 once, then speak naturally from
/// any app. Utterances are segmented by VAD, transcribed by DeepSeek ASR,
/// and run as tasks on the live phone session. No TTS; feedback is the
/// in-app log plus local notifications while backgrounded.
@MainActor @Observable
final class DeepSeekCallController {
    let model = ProbeModel()
    let settings = DeepSeekSettings()
    let listener = DeepSeekVoiceListener()
    let vpnChoice = VPNChoice(.session)

    private(set) var callActive = false
    private(set) var starting = false
    private(set) var taskRunning = false
    private(set) var asrInFlight = 0
    var asrBusy: Bool { asrInFlight > 0 }
    private(set) var transcript = ""
    private(set) var log: [LogEntry] = []
    private(set) var queuedGoal: String?
    /// Structured confirmation carried with the queued goal, if any. Kept
    /// beside the goal text, never encoded into it (P0-1).
    private(set) var queuedConfirmedWhat: String?
    private(set) var disconnected = false

    /// A parked irreversible action, bound to the goal that produced it
    /// and expiring 120 s after it was asked.
    struct PendingConfirm {
        let goal: String
        let what: String
        let createdAt: Date
    }
    private(set) var pendingConfirm: PendingConfirm?
    /// Conversation with pipi: (isPipi, text), newest last.
    private(set) var dialogue: [(id: UUID, isPipi: Bool, text: String)] = []
    @ObservationIgnored private var clarification: ClarificationState?
    @ObservationIgnored private var chatHistory: [(role: String, text: String)] = []
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var speakingUntil = Date.distantPast
    var pendingConfirmWhat: String? { pendingConfirm?.what }
    /// Live mic RMS for the level meter; proves she can hear.
    private(set) var micLevel: Float = 0
    var showSettings = false
    var showSetup = false

    struct LogEntry: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
    }

    @ObservationIgnored private let asr = DeepSeekASRClient()
    @ObservationIgnored private var consumeTask: Task<Void, Never>?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var asrChain: Task<Void, Never>?
    /// Every in-flight ASR task, so hangup cancels all of them — cancelling
    /// only the chain tail orphans the earlier ones (P0-2).
    @ObservationIgnored private var asrTasks: [UUID: Task<Void, Never>] = [:]
    /// Identifies the current call; ASR results captured under an older ID
    /// are dropped as stale even if a new call has already started.
    @ObservationIgnored private var callSessionID = UUID()
    /// Utterance epoch (P0-2): bumped when a stop is processed and on
    /// start/end call. ASR tasks capture it at segment receipt; results
    /// from an older epoch are dropped, so a long utterance overtaken by a
    /// priority “停” cannot restart a task after the stop. Segments spoken
    /// after the stop capture the new epoch and proceed normally.
    @ObservationIgnored private var utteranceEpoch: UInt64 = 0
    @ObservationIgnored private var currentGoal: String?
    @ObservationIgnored private var lastTaskFailed = false
    @ObservationIgnored private var keyReadFailureLogged = false
    @ObservationIgnored private var isBackground = false
    @ObservationIgnored private var wired = false

    var isLandscape: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.interfaceOrientation.isLandscape ?? false
    }

    var statusText: String {
        if starting { return "连接中" }
        if !callActive { return disconnected ? "连接已断开" : "未连接" }
        if listener.isPaused { return "已暂停" }
        if taskRunning { return "执行中" }
        if asrBusy { return "识别中" }
        if listener.isListening { return listener.isSpeaking ? "聆听中（听到你说话）" : "聆听中" }
        return "已暂停"
    }

    func wireCallbacksIfNeeded() {
        guard !wired else { return }
        wired = true
        model.onDeepSeekStatus = { [weak self] status in
            self?.handleAgentStatus(status)
        }
        model.onDeepSeekTaskEnded = { [weak self] status, reason in
            self?.handleTaskEnded(status: status, reason: reason)
        }
        model.onDeepSeekSessionEnded = { [weak self] in
            guard let self, self.callActive || self.starting else { return }
            self.notifyIfBackground(title: "连接已断开",
                                    body: "与 iPad 的控制连接已断开，通话已结束，麦克风已停止聆听。")
            self.endCall(reason: "连接已断开，通话已结束，麦克风已停止聆听。请回 App 重新开始通话。",
                         disconnected: true)
        }
    }

    // MARK: - Scene

    func sceneChanged(phase: ScenePhase) {
        isBackground = phase == .background
        if phase == .inactive && model.pairing {
            model.prepareForSettings()
        } else {
            model.sceneChanged(isBackground: phase == .background,
                               streamingAudio: listener.isListening)
        }
        // A goal queued while foregrounded starts once the user is back in
        // the target app.
        if phase == .background, callActive, !taskRunning,
           pendingConfirm == nil, let queued = queuedGoal {
            let confirmedWhat = queuedConfirmedWhat
            queuedGoal = nil
            queuedConfirmedWhat = nil
            startTask(queued, confirmedWhat: confirmedWhat)
        }
    }

    // MARK: - Call lifecycle

    func startCall() {
        guard !callActive, !starting else { return }
        wireCallbacksIfNeeded()
        switch settings.brainKeyResult() {
        case .found:
            break
        case .notSaved:
            appendLog("还没有保存 \(settings.provider.displayName) API Key，请先在设置里填写。")
            showSettings = true
            return
        case .unavailable:
            appendLog("读不到 API Key（可能锁屏），请解锁 iPad 后重试。")
            return
        }
        if case .notSaved = settings.asrKeyResult() {
            appendLog("还没有保存语音识别（DeepSeek ASR）API Key，请先在设置里填写。")
            showSettings = true
            return
        }
        starting = true
        disconnected = false
        keyReadFailureLogged = false
        callSessionID = UUID()
        utteranceEpoch &+= 1
        let sessionID = callSessionID
        Task { @MainActor in
            defer { starting = false }
            _ = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            guard await AVAudioApplication.requestRecordPermission() else {
                appendLog(DeepSeekVoiceListener.Failure.permissionDenied.chineseMessage)
                return
            }
            guard callSessionID == sessionID else { return }
            do {
                let choice = vpnChoice
                try await model.restorePhone {
                    await choice.confirm()
                }
            } catch {
                handleRestoreFailure(error)
                return
            }
            guard callSessionID == sessionID, !callActive else {
                // Hung up while connecting; don't resurrect the call.
                await model.stop()
                return
            }
            do {
                let stream = try listener.start()
                callActive = true
                model.deepSeekCallActive = true
                appendLog("通话已开始。切到目标 App，直接说话下达任务；说“停”停止当前任务。")
                resetIdleTimer()
                consumeTask = Task { @MainActor [weak self] in
                    for await event in stream {
                        guard let self else { return }
                        self.handleVoiceEvent(event)
                    }
                }
            } catch let failure as DeepSeekVoiceListener.Failure {
                appendLog(failure.chineseMessage)
                // Release the control connection we just restored.
                await model.stop()
            } catch {
                appendLog("麦克风启动失败：\(error.localizedDescription)")
                await model.stop()
            }
        }
    }

    func endCall(reason: String = "通话已结束，麦克风已停止聆听。",
                 disconnected: Bool = false) {
        guard callActive || starting else { return }
        callActive = false
        self.disconnected = disconnected
        model.deepSeekCallActive = false
        queuedGoal = nil
        queuedConfirmedWhat = nil
        pendingConfirm = nil
        currentGoal = nil
        lastTaskFailed = false
        // Invalidate the call session first so any ASR result still in
        // flight is dropped as stale, then cancel every tracked task.
        callSessionID = UUID()
        utteranceEpoch &+= 1
        idleTask?.cancel()
        idleTask = nil
        consumeTask?.cancel()
        consumeTask = nil
        for task in asrTasks.values { task.cancel() }
        asrTasks.removeAll()
        asrChain?.cancel()
        asrChain = nil
        listener.stop()
        model.cancelDeepSeekTask()
        taskRunning = false
        asrInFlight = 0
        appendLog(reason)
        let probeModel = model
        Task { @MainActor in await probeModel.stop() }
    }

    private func handleRestoreFailure(_ error: Error) {
        if error is CancellationError { return }
        if let issue = error as? DiscoveryIssue {
            switch issue {
            case .vpnDisconnected:
                appendLog("本地连接中断。请确认 LocalDevVPN 已开启，再点开始通话。")
            case .localNetworkDenied:
                appendLog("本地网络权限被拒绝，请在系统设置里允许 Sayhand iPad 使用本地网络。")
            case .verificationRejected:
                appendLog("保存的配对被拒绝，需要重新配对。")
                showSetup = true
            case .verificationFailed:
                appendLog("连接验证失败。请保持 iPad 解锁、Wi-Fi 开启后重试。")
            case .browserStopped, .noResponse:
                appendLog("没有找到已配对的设备。请确认 LocalDevVPN 已开启、Wi-Fi 开启。")
            }
            return
        }
        switch error as? GlideReconnectError {
        case .pairing, .choose:
            appendLog("还没有完成配对，先完成手机配对设置。")
            showSetup = true
        case .tunnel:
            appendLog("本地连接未建立。请先开启 LocalDevVPN，再点开始通话。")
        case .network:
            appendLog("连接准备失败，请检查 Wi-Fi 和本地网络权限。")
        case .busy:
            appendLog("手机控制正忙，稍等片刻再试。")
        case .unavailable, .none:
            appendLog("连接失败。请确认 LocalDevVPN 已开启、iPad 已解锁后重试。")
        }
    }

    // MARK: - Voice events and utterances

    private func handleVoiceEvent(_ event: VoiceEvent) {
        switch event {
        case .level(let rms):
            micLevel = rms
        case .speechStarted:
            listener.setSpeaking(true)
            appendLog("听到声音…")
            resetIdleTimer()
        case .segment(let wav):
            listener.setSpeaking(false)
            resetIdleTimer()
            // Echo guard: ignore mic while pipi speaks + short tail,
            // so her own voice never triggers commands.
            if Date() < speakingUntil {
                appendLog("（她说话时听到的声音已忽略）")
                return
            }
            appendLog("识别中…")
            transcribe(wav)
        case .speechDiscarded:
            listener.setSpeaking(false)
            appendLog("声音太短，没听清。")
        case .interrupted:
            appendLog("音频被打断（如来电），聆听已暂停。")
        case .resumed:
            appendLog("聆听已恢复。")
        case .failed(let message):
            if callActive, !listener.isListening {
                // Mic died (interruption / restart failure): end the call
                // instead of pretending to listen.
                notifyIfBackground(title: "通话已结束", body: message)
                endCall(reason: message)
            } else {
                appendLog(message)
            }
        }
    }

    private func transcribe(_ wav: Data) {
        let key: String
        switch settings.asrKeyResult() {
        case .found(let value):
            key = value
        case .notSaved:
            if !keyReadFailureLogged {
                keyReadFailureLogged = true
                appendLog("还没有保存 API Key，这句语音已丢弃。请在设置里填写。")
            }
            return
        case .unavailable:
            if !keyReadFailureLogged {
                keyReadFailureLogged = true
                appendLog("读不到 API Key（可能锁屏），这句语音已丢弃。解锁后重试。")
            }
            return
        }
        let baseURL = settings.deepSeekBaseURL
        let sessionID = callSessionID
        let epoch = utteranceEpoch
        // WAV is 24 kHz mono 16-bit, so duration follows from byte count.
        // Short segments (likely “停”) bypass the serial chain so a stop
        // command is never queued behind a long utterance's recognition.
        let duration = Double(max(0, wav.count - 44)) / 2 / 24000
        let priority = duration < 1.5
        let previous = priority ? nil : asrChain
        asrInFlight += 1
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                self.asrTasks[taskID] = nil
                if self.callSessionID == sessionID {
                    self.asrInFlight = max(0, self.asrInFlight - 1)
                }
            }
            guard self.callActive, self.callSessionID == sessionID else {
                self.appendLog("已丢弃上一通通话的语音识别结果。")
                return
            }
            guard self.utteranceEpoch == epoch else {
                self.appendLog("已丢弃停止前语音的识别结果。")
                return
            }
            do {
                let asrStartedAt = Date()
                let text = try await self.asr.transcribe(
                    wav: wav, key: key, baseURL: baseURL,
                    allowRetry: duration >= 2)
                guard self.callActive, self.callSessionID == sessionID else {
                    self.appendLog("已丢弃上一通通话的语音识别结果。")
                    return
                }
                guard self.utteranceEpoch == epoch else {
                    self.appendLog("已丢弃停止前语音的识别结果。")
                    return
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.askClarification("抱歉主人，我没听清，你再说一次？", context: "")
                } else {
                    self.transcript = trimmed
                    let asrMs = Int(Date().timeIntervalSince(asrStartedAt) * 1000)
                    self.appendLog("你说：\(trimmed)（识别 \(asrMs)ms）")
                    self.handleUtterance(trimmed)
                }
            } catch is CancellationError {
                // Call ended while transcribing.
            } catch let failure as DeepSeekASRClient.Failure {
                guard self.callSessionID == sessionID, self.utteranceEpoch == epoch else { return }
                self.appendLog(failure.chineseMessage)
            } catch {
                guard self.callSessionID == sessionID, self.utteranceEpoch == epoch else { return }
                self.appendLog("语音识别失败，请检查网络后重试。")
            }
        }
        asrTasks[taskID] = task
        if !priority { asrChain = task }
    }

    private func handleUtterance(_ text: String) {
        let candidates = Self.keywordCandidates(text)
        let stopWords: Set<String> = ["停", "停止", "停下", "停一下", "别动", "算了"]
        if !candidates.isDisjoint(with: stopWords) {
            stopCurrentTask(reason: "已停止当前任务。")
            return
        }
        if let clar = clarification {
            clarification = nil
            if clar.isLive() {
                appendDialogue(isPipi: false, text: text)
                submitGoal(clar.resolvedGoal(answer: text))
                return
            }
        }
        if let pending = pendingConfirm {
            // Strict confirmation (P0-1): only an explicit confirm phrase
            // counts. 嗯/好/行/可以 alone must never authorize an
            // irreversible tap.
            let confirmWords: Set<String> = ["确认", "确认执行", "就这么做", "执行吧"]
            let denyWords: Set<String> = ["不要", "取消", "不行", "别", "不用了"]
            let isConfirm = !candidates.isDisjoint(with: confirmWords)
            let isDeny = !candidates.isDisjoint(with: denyWords)
            if Date().timeIntervalSince(pending.createdAt) > 120 {
                pendingConfirm = nil
                appendLog("待确认的操作已过期（超过 2 分钟），已取消：\(pending.what)")
                if isConfirm || isDeny { return }
                // Fall through: treat as a fresh instruction.
            } else if isDeny {
                pendingConfirm = nil
                appendLog("已取消待确认的操作。")
                return
            } else if isConfirm {
                pendingConfirm = nil
                appendLog("已确认，继续执行。")
                // The goal text mentions the confirmation for the model;
                // authorization itself travels structurally as
                // confirmedWhat and is category-checked by the agent.
                submitGoal(pending.goal
                    + "\n用户已确认执行这一次操作：\(pending.what)"
                    + "。只执行这一次已确认的操作；其他不可逆操作仍须再次确认。",
                    confirmedWhat: pending.what)
                return
            } else {
                // A different instruction explicitly cancels the pending
                // confirmation instead of silently replacing it.
                pendingConfirm = nil
                appendLog("已取消待确认的操作（\(pending.what)），改为执行新指令。")
            }
        }
        submitGoal(text)
    }

    /// Exact-ish keyword matching: strip punctuation/spaces, and also try
    /// dropping trailing particles （停吧 -> 停）.
    private static func keywordCandidates(_ text: String) -> Set<String> {
        let stripped = text.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.punctuationCharacters.contains($0)
        }
        let base = String(String.UnicodeScalarView(stripped))
        var trimmed = base
        while let last = trimmed.last, "吧了啊呀哦呢".contains(last), trimmed.count > 1 {
            trimmed.removeLast()
        }
        return [base, trimmed]
    }

    // MARK: - Tasks

    func submitText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard callActive else {
            appendLog("请先点“开始通话”连接，再发送文字任务。")
            return
        }
        transcript = trimmed
        appendLog("文字任务：\(trimmed)")
        resetIdleTimer()
        handleUtterance(trimmed)
    }

    private func submitGoal(_ goal: String, confirmedWhat: String? = nil) {
        // Mentioning 打开 is not a command: questions/hypotheticals are
        // chat, ambiguous mentions ask first. Only clear imperatives run.
        if confirmedWhat == nil {
            switch IntentGuard.classify(goal) {
            case .chat:
                chatReply(to: goal)
                return
            case .ambiguous:
                askClarification("主人，你是让我打开吗？打开哪个？", context: goal)
                return
            case .command:
                break
            }
        }
        // High-confidence native commands run instantly, no model.
        if let native = NativeCommandMatcher.match(goal) {
            executeNative(native, heard: goal)
            return
        }
        // Uncertain utterance: let the brain model understand intent
        // (colloquial names, ASR homophones) instead of demanding
        // precise speech. Confirmed resubmits skip parsing.
        if confirmedWhat == nil, case .found(let key) = settings.brainKeyResult() {
            appendLog("听到「\(goal)」，正在理解你的意思…")
            let provider = settings.provider
            let baseURL = settings.config.baseURL
            let modelName = settings.config.model
            Task { @MainActor [weak self] in
                guard let self else { return }
                let intent = await Self.parseIntent(
                    transcript: goal, provider: provider, baseURL: baseURL,
                    model: modelName, key: key)
                switch intent {
                case .home(let reason):
                    self.appendLog("理解为：返回桌面（\(reason)）")
                    self.executeNative(.home, heard: goal)
                case .openApp(let name, let reason):
                    self.appendLog("理解为：打开「\(name)」\(reason.isEmpty ? "" : "（\(reason)）")")
                    self.executeNative(.openApp(name: name), heard: goal)
                case .stop:
                    self.stopCurrentTask(reason: "已停止当前任务。")
                case .task(let taskGoal, let reason):
                    self.appendLog("理解为任务：\(taskGoal)\(reason.isEmpty ? "" : "（\(reason)）")")
                    self.submitTaskGoal(taskGoal.isEmpty ? goal : taskGoal)
                case .chat:
                    self.chatReply(to: goal)
                case .unknown(let reason):
                    self.askClarification(
                        "抱歉主人，我没太听懂，你是想让我打开什么，还是做件事？",
                        context: goal)
                    _ = reason
                case .confirm, nil:
                    self.submitTaskGoal(goal)
                }
            }
            return
        }
        submitTaskGoal(goal, confirmedWhat: confirmedWhat)
    }

    private func executeNative(_ native: NativeCommand, heard goal: String) {
        if taskRunning {
            model.cancelDeepSeekTask()
            taskRunning = false
            appendLog("已停止当前任务，优先执行：\(native.logDescription)")
        }
        queuedGoal = nil
        queuedConfirmedWhat = nil
        appendLog("听到「\(goal)」，识别为：\(native.logDescription)，立即执行")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.model.performNativeCommand(native)
            if result == true {
                self.appendLog("已执行：\(native.logDescription)。继续说话可下达下一个任务。")
            } else if case .openApp(let name) = native {
                let msg = "没找到这个 App：听到「\(goal)」，按「\(name)」查找没找到（未安装或名称对不上），或连接未就绪。"
                self.appendLog(msg)
                self.notifyIfBackground(title: "没找到这个 App", body: msg)
            } else {
                self.appendLog("没能执行：\(native.logDescription)（听到「\(goal)」），连接未就绪，请确认 LocalDevVPN 已开启。")
            }
        }
    }

    private func submitTaskGoal(_ goal: String, confirmedWhat: String? = nil) {
        if taskRunning {
            queuedGoal = goal
            queuedConfirmedWhat = confirmedWhat
            appendLog("当前任务执行中，新任务已排队（只保留最新一条）。")
        } else {
            startTask(goal, confirmedWhat: confirmedWhat)
        }
    }

    /// One small text-only intent request to the brain model.
    private static func parseIntent(transcript: String, provider: BrainProviderKind,
                                    baseURL: String, model: String,
                                    key: String) async -> ParsedIntent? {
        guard let url = BrainEndpoints.responsesURL(provider: provider, baseURL: baseURL),
              let body = try? IntentRequest.body(
                provider: provider, model: model, transcript: transcript,
                appNames: Array(Set(NativeCommandMatcher.appAliases.values)).sorted())
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return IntentRequest.parse(data)
    }

    private func startTask(_ goal: String, confirmedWhat: String? = nil) {
        guard callActive else { return }
        let key: String
        switch settings.brainKeyResult() {
        case .found(let value):
            key = value
        case .notSaved:
            appendLog("\(settings.provider.displayName) API Key 已被清除，请在设置里重新填写。")
            showSettings = true
            return
        case .unavailable:
            appendLog("读不到 API Key（可能锁屏），任务未开始。解锁后重试。")
            return
        }
        currentGoal = goal
        lastTaskFailed = false
        if model.startDeepSeekTask(goal: goal, key: key,
                                   baseURL: settings.config.baseURL,
                                   model: settings.config.model,
                                   provider: settings.provider,
                                   reasoningEffort: settings.config.reasoningEffort,
                                   doubleSend: settings.doubleSend,
                                   confirmedIrreversible: confirmedWhat) {
            taskRunning = true
            appendLog(isBackground
                ? "开始执行：\(goal)"
                : "任务已就绪，请切到目标 App，切换后自动开始执行。")
        } else {
            appendLog("触控通道未就绪或连接已断开，任务未开始。请回 App 检查连接后重试。")
            notifyIfBackground(title: "Sayhand iPad", body: "连接未就绪，任务未开始，请回 App 检查。")
        }
    }

    func stopCurrentTask(reason: String = "已停止当前任务。") {
        synthesizer.stopSpeaking(at: .immediate)
        speakingUntil = .distantPast
        clarification = nil
        // Invalidate every ASR segment received before this stop (voice
        // keyword or the stop button): a slower long utterance must not
        // land afterwards and restart a task (P0-2).
        utteranceEpoch &+= 1
        let hadQueued = queuedGoal != nil
        queuedGoal = nil
        queuedConfirmedWhat = nil
        pendingConfirm = nil
        if taskRunning {
            model.cancelDeepSeekTask()
            appendLog(reason)
        } else if hadQueued {
            appendLog("已取消排队任务。")
        } else {
            appendLog("当前没有正在执行的任务。")
        }
    }

    private func handleAgentStatus(_ status: String) {
        guard callActive else { return }
        if status.hasPrefix(DeepSeekAgent.needsConfirmPrefix) {
            let what = String(status.dropFirst(DeepSeekAgent.needsConfirmPrefix.count))
            pendingConfirm = PendingConfirm(goal: currentGoal ?? transcript,
                                            what: what, createdAt: Date())
            appendLog("需要确认：\(what)。说“确认”继续，说“不要”取消（2 分钟内有效）。")
            notifyIfBackground(title: "需要你的确认", body: "\(what)。回到 Sayhand iPad 或直接说“确认”。")
        } else if status.hasPrefix(DeepSeekAgent.taskFailedPrefix) {
            lastTaskFailed = true
            appendLog(String(status.dropFirst(DeepSeekAgent.taskFailedPrefix.count)))
        } else if !status.isEmpty {
            appendLog(status)
        }
    }

    @discardableResult
    private func expirePendingConfirmIfNeeded() -> Bool {
        guard let pending = pendingConfirm,
              Date().timeIntervalSince(pending.createdAt) > 120 else { return false }
        pendingConfirm = nil
        appendLog("待确认的操作已过期（超过 2 分钟），已取消：\(pending.what)")
        return true
    }

    private func handleTaskEnded(status: PhoneActionRunner.Status, reason: String?) {
        taskRunning = false
        guard callActive else { return }
        expirePendingConfirmIfNeeded()
        if pendingConfirm != nil {
            // Parked for confirmation; the finish was the agent asking.
            // Queued tasks must not auto-start and change the screen the
            // user is about to confirm against.
            if queuedGoal != nil {
                appendLog("有排队任务，等待确认期间暂不启动。")
            }
        } else if status == .completed && lastTaskFailed {
            appendLog("任务未完成。继续说话可下达下一个任务。")
            notifyIfBackground(title: "任务未完成", body: currentGoal ?? "任务未完成。")
        } else if status == .completed {
            appendLog("任务完成。继续说话可下达下一个任务。")
            notifyIfBackground(title: "任务完成", body: currentGoal ?? "任务已完成。")
        } else {
            appendLog("任务结束：\(Self.chineseReason(reason))")
            if reason == "agentFailed" || reason == "runTimedOut" || reason == "decisionTimedOut"
                || reason == "screenChangedDuringDecision" || reason == "pasteTextFailed" {
                notifyIfBackground(title: "任务未完成", body: Self.chineseReason(reason))
            }
        }
        currentGoal = nil
        lastTaskFailed = false
        if reason == "sessionEnded" {
            endCall(reason: "连接已断开，通话已结束，麦克风已停止聆听。请回 App 重新开始通话。",
                    disconnected: true)
            return
        }
        if pendingConfirm == nil, let queued = queuedGoal {
            if isBackground {
                let confirmedWhat = queuedConfirmedWhat
                queuedGoal = nil
                queuedConfirmedWhat = nil
                startTask(queued, confirmedWhat: confirmedWhat)
            } else {
                appendLog("排队任务已就绪，切回目标 App 后自动开始。")
            }
        }
    }

    private static func chineseReason(_ reason: String?) -> String {
        switch reason {
        case "stoppedByUser": "已手动停止。"
        case "returnedToForeground": "回到 App，已停止当前任务。"
        case "sessionEnded": "控制连接已断开。"
        case "replacedByNewRun": "连接已重置。"
        case "runTimedOut": "执行超时（5 分钟）。"
        case "decisionTimedOut": "DeepSeek 响应超时。"
        case "freshFrameTimedOut": "画面中断，无法继续。"
        case "agentFailed": "执行出错（详见上方日志）。"
        case "decisionLimit", "inputLimit", "tapLimit": "达到单任务步数上限。"
        case "inputContextChanged": "画面或触控状态变化，已停止以策安全。"
        case "deliveryUncertainNoRetry": "触控送达不确定，已停止且不重试。"
        case "screenDimensionsChanged": "屏幕方向或尺寸变化（请保持竖屏）。"
        case "invalidWait", "invalidTap", "invalidSwipe", "unsupportedText": "模型给出了无效操作，已停止。"
        case "staleDecision": "决策时画面已过期，已停止。"
        case "screenChangedDuringDecision": "画面已变化，已取消这一步，请再说一次。"
        case "appLaunchFailed": "没能打开这个 App（可能没安装或名称对不上），已停止。请确认 App 名称再说一次。"
        case "pasteTextFailed": "粘贴文字失败（剪贴板不可用或输入框未聚焦），已停止。请先点进输入框再说一次。"
        case "invalidAppName": "App 名称无效，已停止。"
        case nil: "未知原因。"
        default: "已停止（\(reason ?? "")）。"
        }
    }

    // MARK: - Idle timer, log, notifications

    private func resetIdleTimer() {
        idleTask?.cancel()
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard let self, !Task.isCancelled, self.callActive else { return }
            self.notifyIfBackground(title: "通话已自动结束",
                                    body: "10 分钟没有听到语音，麦克风已停止聆听。")
            self.endCall(reason: "10 分钟没有听到语音，通话已自动结束，麦克风已停止聆听。")
        }
    }


    // MARK: - Conversation (pipi)

    func appendDialogue(isPipi: Bool, text: String) {
        dialogue.append((id: UUID(), isPipi: isPipi, text: text))
        if dialogue.count > 30 { dialogue.removeFirst(dialogue.count - 30) }
        appendLog(isPipi ? "皮皮：\(text)" : "你：\(text)")
    }

    /// Speak + bubble + background notification. System TTS is free.
    func say(_ text: String) {
        appendDialogue(isPipi: true, text: text)
        notifyIfBackground(title: "皮皮", body: text)
        guard settings.ttsEnabled else { return }
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.52
        // Rough duration estimate for the echo guard.
        speakingUntil = Date().addingTimeInterval(
            Double(text.count) * 0.22 + 0.6)
        synthesizer.speak(utterance)
    }

    func askClarification(_ question: String, context: String) {
        clarification = ClarificationState(question: question, context: context)
        say(question)
    }

    private func chatReply(to text: String) {
        appendDialogue(isPipi: false, text: text)
        chatHistory.append((role: "user", text: text))
        if chatHistory.count > 12 { chatHistory.removeFirst(chatHistory.count - 12) }
        guard case .found(let key) = settings.brainKeyResult() else {
            say("主人，我还没连上大脑，先在设置里填一下 Key 吧。")
            return
        }
        let provider = settings.provider
        let baseURL = settings.config.baseURL
        let modelName = settings.config.model
        let history = chatHistory
        // She lives here and the frame stream is continuous: chat
        // always carries the newest live frame by default, so screen /
        // dock / app questions are answered from what she actually
        // sees right now — never "no screenshot".
        let screen = model.latestScreenJPEG()
        if screen != nil {
            appendLog("（带实时画面回答：\(model.liveScreenStatus)）")
        } else if ScreenQuestion.refersToScreen(text) {
            appendLog("实时画面未连接，无法看屏。")
            say("主人，实时画面现在没连上，我看不到屏幕。确认 LocalDevVPN 开着、通话在进行，我就能一直看着。")
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let url = BrainEndpoints.responsesURL(provider: provider, baseURL: baseURL),
                  let body = try? ChatRequest.body(provider: provider, model: modelName,
                                                   history: history, screenJPEG: screen)
            else { self.say("主人，我这边有点卡，稍后再聊？"); return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let reply = ChatRequest.parseReply(data) else {
                self.say("主人，我没想好怎么回，你再说一遍？")
                return
            }
            self.chatHistory.append((role: "assistant", text: reply))
            self.say(reply)
        }
    }

    private func appendLog(_ text: String) {
        log.append(LogEntry(text: text))
        if log.count > 20 { log.removeFirst(log.count - 20) }
    }

    private func notifyIfBackground(title: String, body: String) {
        guard isBackground else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - Home UI

struct DeepSeekHome: View {
    @State private var controller = DeepSeekCallController()
    @Environment(\.scenePhase) private var phase
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var textInput = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    statusCard
                    callButton
                    if controller.taskRunning || controller.queuedGoal != nil {
                        Button(role: .destructive) {
                            controller.stopCurrentTask()
                        } label: {
                            Label("停止当前任务", systemImage: "stop.circle")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                    textFallback
                    if !returning && !controller.callActive {
                        pairingHint
                    }
                    dialogueList
                    instructions
                    logList
                }
                .padding(20)
            }
            .navigationTitle("Sayhand iPad")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        controller.showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
            .inlineVPNChoice(controller.vpnChoice)
        }
        .sheet(isPresented: $controller.showSettings) {
            DeepSeekSettingsView(controller: controller)
        }
        .sheet(isPresented: $controller.showSetup) {
            NavigationStack { PhoneSetup(model: controller.model) }
        }
        .onAppear { controller.wireCallbacksIfNeeded() }
        .onChange(of: phase) { _, next in
            controller.sceneChanged(phase: next)
        }
    }

    private var statusColor: Color {
        if controller.starting { return .orange }
        if !controller.callActive { return .gray }
        if controller.listener.isPaused { return .orange }
        if controller.taskRunning { return .blue }
        if controller.asrBusy { return .purple }
        return .green
    }

    private var statusCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Circle().fill(statusColor).frame(width: 14, height: 14)
                Text(controller.statusText)
                    .font(.title2.weight(.semibold))
                Spacer()
                Image(systemName: controller.callActive ? "mic.fill" : "mic.slash")
                    .foregroundStyle(controller.callActive ? .green : .secondary)
            }
            if controller.callActive {
                HStack(spacing: 8) {
                    Text("麦克风")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ProgressView(value: min(1, Double(controller.micLevel) * 12))
                        .tint(controller.micLevel > 0.01 ? .green : .gray)
                    Text(controller.listener.isSpeaking ? "听到你说话" : "聆听中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(controller.model.liveScreenStatus)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.secondary)
            }
            if !controller.transcript.isEmpty {
                Text("最近一句：\(controller.transcript)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.secondary)
            }
            if let queued = controller.queuedGoal {
                Text("排队中：\(queued)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.secondary)
            }
            if controller.isLandscape {
                Text("当前是横屏：普通任务需要竖屏，请旋转 iPad；“返回桌面/打开 App”不受影响。")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.orange)
            }
            if let what = controller.pendingConfirmWhat {
                Text("等待确认：\(what)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
    }

    private var callButton: some View {
        Button {
            if controller.callActive {
                controller.endCall()
            } else {
                controller.startCall()
            }
        } label: {
            Label(controller.callActive ? "结束通话" : "开始通话",
                  systemImage: controller.callActive ? "phone.down.fill" : "phone.fill")
                .font(.title3.weight(.bold))
                .frame(maxWidth: .infinity, minHeight: 60)
        }
        .buttonStyle(.borderedProminent)
        .tint(controller.callActive ? .red : .green)
        .disabled(controller.starting)
    }

    private var textFallback: some View {
        HStack(spacing: 10) {
            TextField("文字任务（通话中可用）", text: $textInput)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.send)
                .onSubmit(sendText)
            Button("发送任务", action: sendText)
                .buttonStyle(.bordered)
                .disabled(textInput.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func sendText() {
        controller.submitText(textInput)
        textInput = ""
    }

    private var pairingHint: some View {
        VStack(spacing: 10) {
            Text("还没有完成配对？先开启 LocalDevVPN，再完成配对设置。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("打开配对设置") { controller.showSetup = true }
                .buttonStyle(.bordered)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
    }


    private var dialogueList: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !controller.dialogue.isEmpty {
                Text("和皮皮说话").font(.headline)
                ForEach(controller.dialogue, id: \.id) { entry in
                    HStack {
                        if entry.isPipi { Spacer(minLength: 40) }
                        Text(entry.text)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(entry.isPipi
                                ? Color.pink.opacity(0.18)
                                : Color.blue.opacity(0.15),
                                in: RoundedRectangle(cornerRadius: 14))
                        if !entry.isPipi { Spacer(minLength: 40) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("使用方法").font(.headline)
            Text("1. 先开启 LocalDevVPN，iPad 保持竖屏、解锁。")
            Text("2. 点“开始通话”，然后切到目标 App，直接说话下达任务，不用按住任何按钮。")
            Text("3. 回到本 App 会停止当前任务；也可以直接说“停”。")
            Text("4. 发送、删除、付款等操作会先请你确认，说“确认”才继续。")
            Text("5. 点“结束通话”停止聆听；10 分钟没说话也会自动结束。")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var logList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("记录").font(.headline)
            if controller.log.isEmpty {
                Text("暂无记录。")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
            }
            ForEach(controller.log.reversed()) { entry in
                HStack(alignment: .top, spacing: 8) {
                    Text(entry.time, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(entry.text).font(.subheadline)
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Settings UI

private struct DeepSeekSettingsView: View {
    let controller: DeepSeekCallController
    @Environment(\.dismiss) private var dismiss
    @State private var providerInput: BrainProviderKind = .deepseek
    @State private var keyInput = ""
    @State private var modelInput = ""
    @State private var baseInput = ""
    @State private var effortInput = "none"
    @State private var asrKeyInput = ""
    @State private var doubleSendInput = true
    @State private var ttsInput = true
    @State private var errorText = ""
    @State private var showSetup = false
    @State private var confirmClearKey = false

    private var settings: DeepSeekSettings { controller.settings }
    private var hasProviderKey: Bool { settings.hasKeys[providerInput] ?? false }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("视觉大脑", selection: $providerInput) {
                        ForEach(BrainProviderKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .onChange(of: providerInput) { _, kind in loadConfig(kind) }
                    SecureField(hasProviderKey
                                    ? "\(providerInput.displayName) API Key（已保存，留空不修改）"
                                    : "\(providerInput.displayName) API Key",
                                text: $keyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("模型（默认 \(providerInput.defaultModel)）", text: $modelInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Base URL（默认 \(providerInput.defaultBaseURL)）", text: $baseInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Toggle("双发竞速（同请求发两次取先回的，费用翻倍）",
                           isOn: $doubleSendInput)
                    Toggle("皮皮语音回复（系统朗读，免费）", isOn: $ttsInput)
                    Picker("思考强度", selection: $effortInput) {
                        Text("关（最快）").tag("none")
                        Text("低").tag("low")
                        Text("中").tag("medium")
                    }
                    if hasProviderKey {
                        Button("清除 \(providerInput.displayName) API Key", role: .destructive) {
                            confirmClearKey = true
                        }
                    }
                } header: {
                    Text("视觉大脑（看截图做决策）")
                } footer: {
                    Text("选 KEY RUO（GPT）时填 KEY RUO 的 Key，模型默认 gpt-6.3-astra，请求从 iPad 本机网络发出。截图会发送给所选大脑的服务器。")
                }
                Section {
                    SecureField(settings.hasASRKey
                                    ? "DeepSeek ASR API Key（已保存，留空不修改）"
                                    : "DeepSeek ASR API Key（留空则用 DeepSeek 大脑的 Key）",
                                text: $asrKeyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if settings.hasASRKey {
                        Button("清除 ASR API Key", role: .destructive) {
                            do { try settings.clearASRKey(); errorText = "" }
                            catch { errorText = "清除失败，请解锁 iPad 后重试。" }
                        }
                    }
                } header: {
                    Text("语音识别（DeepSeek ASR）")
                } footer: {
                    Text("GPT 大脑不带语音识别，听你说话仍用 DeepSeek ASR。没单独填 ASR Key 时，自动用 DeepSeek 大脑保存的 Key。")
                }
                if !errorText.isEmpty {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
                Section {
                    Button("保存") { save() }
                }
                Section("手机配对") {
                    Button("打开配对 / 连接设置") { showSetup = true }
                    Text("配对向导里包含连接与触控验证。开始通话前请先开启 LocalDevVPN。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showSetup) {
                NavigationStack { PhoneSetup(model: controller.model) }
            }
            .confirmationDialog("清除 \(providerInput.displayName) API Key？",
                                isPresented: $confirmClearKey) {
                Button("清除", role: .destructive) {
                    do { try settings.clearKey(for: providerInput); errorText = "" }
                    catch { errorText = "清除失败，请解锁 iPad 后重试。" }
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear {
                providerInput = settings.provider
                doubleSendInput = settings.doubleSend
                ttsInput = settings.ttsEnabled
                loadConfig(settings.provider)
            }
        }
    }

    private func loadConfig(_ kind: BrainProviderKind) {
        let config = settings.configs[kind]
        modelInput = config?.model ?? kind.defaultModel
        baseInput = config?.baseURL ?? kind.defaultBaseURL
        effortInput = config?.reasoningEffort ?? kind.defaultReasoningEffort
        keyInput = ""
    }

    private func save() {
        do {
            try settings.save(provider: providerInput, key: keyInput, model: modelInput,
                              baseURL: baseInput, reasoningEffort: effortInput,
                              asrKey: asrKeyInput, doubleSend: doubleSendInput,
                              ttsEnabled: ttsInput)
            keyInput = ""
            asrKeyInput = ""
            errorText = ""
            dismiss()
        } catch let error as DeepSeekSettingsError {
            errorText = error.chineseMessage
        } catch {
            errorText = "保存失败，请重试。"
        }
    }
}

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
    private(set) var pendingConfirmWhat: String?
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
    @ObservationIgnored private var currentGoal: String?
    @ObservationIgnored private var pendingConfirmGoal: String?
    @ObservationIgnored private var isBackground = false
    @ObservationIgnored private var wired = false

    var statusText: String {
        if starting { return "连接中" }
        if !callActive { return "未连接" }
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
        if phase == .background, callActive, !taskRunning, let queued = queuedGoal {
            queuedGoal = nil
            startTask(queued)
        }
    }

    // MARK: - Call lifecycle

    func startCall() {
        guard !callActive, !starting else { return }
        wireCallbacksIfNeeded()
        guard settings.currentKey() != nil else {
            appendLog("还没有保存 DeepSeek API Key，请先在设置里填写。")
            showSettings = true
            return
        }
        starting = true
        Task { @MainActor in
            defer { starting = false }
            _ = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            guard await AVAudioApplication.requestRecordPermission() else {
                appendLog(DeepSeekVoiceListener.Failure.permissionDenied.chineseMessage)
                return
            }
            do {
                let choice = vpnChoice
                try await model.restorePhone {
                    await choice.confirm()
                }
            } catch {
                handleRestoreFailure(error)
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
            } catch {
                appendLog("麦克风启动失败：\(error.localizedDescription)")
            }
        }
    }

    func endCall(reason: String = "通话已结束，麦克风已停止聆听。") {
        guard callActive || starting else { return }
        callActive = false
        model.deepSeekCallActive = false
        queuedGoal = nil
        pendingConfirmWhat = nil
        pendingConfirmGoal = nil
        currentGoal = nil
        idleTask?.cancel()
        idleTask = nil
        consumeTask?.cancel()
        consumeTask = nil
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
        case .speechStarted:
            listener.setSpeaking(true)
            resetIdleTimer()
        case .segment(let wav):
            listener.setSpeaking(false)
            resetIdleTimer()
            transcribe(wav)
        case .interrupted:
            appendLog("音频被打断（如来电），聆听已暂停。")
        case .resumed:
            appendLog("聆听已恢复。")
        case .failed(let message):
            appendLog(message)
        }
    }

    private func transcribe(_ wav: Data) {
        guard let key = settings.currentKey() else { return }
        let baseURL = settings.baseURL
        let previous = asrChain
        asrInFlight += 1
        asrChain = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.asrInFlight = max(0, self.asrInFlight - 1) }
            guard self.callActive else { return }
            do {
                let text = try await self.asr.transcribe(wav: wav, key: key, baseURL: baseURL)
                guard self.callActive else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.appendLog("没听清，请再说一次。")
                } else {
                    self.transcript = trimmed
                    self.appendLog("你说：\(trimmed)")
                    self.handleUtterance(trimmed)
                }
            } catch is CancellationError {
                // Call ended while transcribing.
            } catch let failure as DeepSeekASRClient.Failure {
                self.appendLog(failure.chineseMessage)
            } catch {
                self.appendLog("语音识别失败，请检查网络后重试。")
            }
        }
    }

    private func handleUtterance(_ text: String) {
        let candidates = Self.keywordCandidates(text)
        let stopWords: Set<String> = ["停", "停止", "停下", "停一下", "别动", "算了"]
        if !candidates.isDisjoint(with: stopWords) {
            stopCurrentTask(reason: "已停止当前任务。")
            return
        }
        if pendingConfirmWhat != nil {
            let denyWords: Set<String> = ["不要", "取消", "不行", "别", "不用了"]
            let confirmWords: Set<String> = ["确认", "可以", "继续", "好", "好的", "行", "对", "是的", "嗯", "执行"]
            if !candidates.isDisjoint(with: denyWords) {
                pendingConfirmWhat = nil
                pendingConfirmGoal = nil
                appendLog("已取消待确认的操作。")
                return
            }
            if !candidates.isDisjoint(with: confirmWords),
               let goal = pendingConfirmGoal, let what = pendingConfirmWhat {
                pendingConfirmWhat = nil
                pendingConfirmGoal = nil
                appendLog("已确认，继续执行。")
                submitGoal(goal + "\n用户已确认：\(what)，继续执行该操作，不要再次询问确认。")
                return
            }
            // A different instruction supersedes the pending confirmation.
            pendingConfirmWhat = nil
            pendingConfirmGoal = nil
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

    private func submitGoal(_ goal: String) {
        if taskRunning {
            queuedGoal = goal
            appendLog("当前任务执行中，新任务已排队（只保留最新一条）。")
        } else {
            startTask(goal)
        }
    }

    private func startTask(_ goal: String) {
        guard callActive else { return }
        guard let key = settings.currentKey() else {
            appendLog("API Key 已被清除，请在设置里重新填写。")
            showSettings = true
            return
        }
        currentGoal = goal
        if model.startDeepSeekTask(goal: goal, key: key,
                                   baseURL: settings.baseURL, model: settings.model) {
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
        let hadQueued = queuedGoal != nil
        queuedGoal = nil
        pendingConfirmWhat = nil
        pendingConfirmGoal = nil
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
            pendingConfirmWhat = what
            pendingConfirmGoal = currentGoal ?? transcript
            appendLog("需要确认：\(what)。说“确认”继续，说“不要”取消。")
            notifyIfBackground(title: "需要你的确认", body: "\(what)。回到 Sayhand iPad 或直接说“确认”。")
        } else if !status.isEmpty {
            appendLog(status)
        }
    }

    private func handleTaskEnded(status: PhoneActionRunner.Status, reason: String?) {
        taskRunning = false
        guard callActive else { return }
        if pendingConfirmWhat != nil {
            // Parked for confirmation; the finish was the agent asking.
        } else if status == .completed {
            appendLog("任务完成。继续说话可下达下一个任务。")
            notifyIfBackground(title: "任务完成", body: currentGoal ?? "任务已完成。")
        } else {
            appendLog("任务结束：\(Self.chineseReason(reason))")
            if reason == "agentFailed" || reason == "runTimedOut" || reason == "decisionTimedOut" {
                notifyIfBackground(title: "任务未完成", body: Self.chineseReason(reason))
            }
        }
        currentGoal = nil
        if reason == "sessionEnded" {
            endCall(reason: "与 iPad 的控制连接已断开，通话已结束。请回 App 重新开始通话。")
            return
        }
        if let queued = queuedGoal {
            if isBackground {
                queuedGoal = nil
                startTask(queued)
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
    @State private var keyInput = ""
    @State private var modelInput = ""
    @State private var baseInput = ""
    @State private var errorText = ""
    @State private var showSetup = false
    @State private var confirmClearKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(controller.settings.hasKey
                                    ? "API Key（已保存，留空不修改）"
                                    : "DeepSeek API Key",
                                text: $keyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("模型（默认 deepseek-flash）", text: $modelInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Base URL（默认 https://api.deepseek.com）", text: $baseInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    if !errorText.isEmpty {
                        Text(errorText).foregroundStyle(.red)
                    }
                    Button("保存") { save() }
                    if controller.settings.hasKey {
                        Button("清除已保存的 API Key", role: .destructive) {
                            confirmClearKey = true
                        }
                    }
                } header: {
                    Text("DeepSeek")
                } footer: {
                    Text("API Key 只保存在本机钥匙串里。通话时，你的语音片段会发送给 DeepSeek 识别，屏幕截图会发送给 DeepSeek 视觉模型。")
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
            .confirmationDialog("清除已保存的 API Key？", isPresented: $confirmClearKey) {
                Button("清除", role: .destructive) {
                    do {
                        try controller.settings.clearKey()
                        errorText = ""
                    } catch {
                        errorText = "清除失败，请解锁 iPad 后重试。"
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear {
                modelInput = controller.settings.model
                baseInput = controller.settings.baseURL
            }
        }
    }

    private func save() {
        do {
            try controller.settings.save(key: keyInput, model: modelInput, baseURL: baseInput)
            keyInput = ""
            errorText = ""
            dismiss()
        } catch let error as DeepSeekSettingsError {
            errorText = error.chineseMessage
        } catch {
            errorText = "保存失败，请重试。"
        }
    }
}

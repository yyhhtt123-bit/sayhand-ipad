import DeviceHubClient
import DeviceHubMedia
import Foundation
import Observation
import CellUse
import CellUseRuntime

@MainActor @Observable
final class OnDeviceAgentRun {
    struct Report: Encodable {
        let provider: String
        let apiVersion = 1
        let capabilities = ["tap", "swipe", "typeText", "pasteText", "home", "openApp", "wait", "finish"]
        var userConfirmedControlResult = false
        let executionMode: String
        let minimumBackgroundSeconds: Double
        let runTimeoutSeconds: Double
        var runner: PhoneActionRunner.Snapshot
        var intermediateImageReceived = false
        var finalImageReceived = false
        var userConfirmedZeroSevenSeventySeven = false
    }
    private(set) var report: Report
    private(set) var intermediateImage: RemoteDisplayFrame?
    private(set) var finalImage: RemoteDisplayFrame?
    @ObservationIgnored private let runtime: CellUseRuntime
    let demo: String
    var runID: UUID { runtime.runID }
    var active: Bool { runtime.active }

    init(runID: UUID, session: DeviceSession, agent: any PhoneAgent, providerName: String,
         extended: Bool = false, demo: String = "calculator", onEnded: @escaping () -> Void) {
        var configuration = PhoneActionRunner.Configuration()
        if demo == "Glide" {
            configuration.initialDelay = 4
            configuration.decisionTimeout = 10
            configuration.maximumDecisionFrameAge = 10
            configuration.maximumDecisions = 4
        }
        if demo == "DeepSeek" {
            // Voice task on a live call session: up to 40 steps / 5 minutes
            // per task. Decision budget is tight on purpose (P0-4): a tap
            // decided from a stale screenshot can hit the wrong control if
            // the page changed meanwhile. 30 s is still generous for
            // effort-none DeepSeek steps (typically 2-6 s); the runner also
            // rejects decisions whose frame is >35 s old and requires a
            // fresh frame (<=2.5 s) before acting, and the runtime cancels
            // the step if the frame content changed materially meanwhile
            // (maximumFrameChange, P1). Residual risk: video/animation can
            // false-positive that check; the user just repeats the request.
            configuration.initialDelay = 0.4
            configuration.decisionTimeout = 30
            configuration.maximumDecisionFrameAge = 35
            configuration.maximumFrameAge = 2.5
            configuration.maximumFrameChange = 0.12
            configuration.frameTimeout = 20
            configuration.runTimeout = 300
            configuration.maximumDecisions = 40
            configuration.maximumInputs = 40
            configuration.maximumTaps = 40
            configuration.afterTapDelay = 0.45
            configuration.deliveryTimeout = 10
        }
        if extended { configuration.initialDelay = 60; configuration.runTimeout = 95 }
        self.demo = demo
        runtime = CellUseRuntime(runID: runID, session: session, agent: agent, configuration: configuration)
        report = Report(provider: providerName, executionMode: extended ? "continuedProcessing" : "ordinaryBackground",
                        minimumBackgroundSeconds: configuration.initialDelay, runTimeoutSeconds: configuration.runTimeout,
                        runner: runtime.snapshot)
        runtime.onUpdate = { [weak self] snapshot in self?.report.runner = snapshot }
        runtime.onObservation = { [weak self] frame, snapshot in
            guard let self else { return }
            if snapshot.acceptedInputCount == 1 && self.intermediateImage == nil {
                self.intermediateImage = frame; self.report.intermediateImageReceived = true
            }
            if (self.demo != "calculator" && snapshot.acceptedInputCount >= 1) || snapshot.acceptedTapCount == 2 {
                self.finalImage = frame; self.report.finalImageReceived = true
            }
        }
        runtime.onEnded = onEnded
        // Direct app launch via the paired app service, by display name
        // (e.g. 微信). No icon hunting; failure stops the task clearly.
        let launcher = PairedLauncher()
        runtime.onOpenApp = { [weak self] name in
            let (opened, _) = try await launcher.openApp(.installedApp(name.lowercased())) {
                self?.runtime.active ?? false
            }
            guard opened else { throw GlideError("App launch failed: \(name)") }
        }
        // Chinese/long text via the clipboard: stage the text, then
        // Command-V into the focused field (same channel as GlideLive).
        // The session is captured directly; the runtime already retains
        // it for the whole run, so this adds no cycle.
        runtime.onPasteText = { [weak self] text in
            try await PairedLauncher.withStagedText(text) {
                guard self?.runtime.active ?? false else {
                    throw GlideError("Paste cancelled.")
                }
                try await KeyRelease.send {
                    try await session.command(.keyTap(.character("v"), modifiers: [.command]))
                }
            }
        }
    }
    func beginBackground(at time: Double) { runtime.start(at: time) }
    func receive(_ frame: RemoteDisplayFrame, inputReady: Bool) { runtime.receive(frame, inputReady: inputReady) }
    func cancel(_ reason: String, notify: Bool = true) { runtime.cancel(reason, notify: notify) }
    func updateInputReadiness(_ ready: Bool) { runtime.updateInputReadiness(ready) }
    func confirmDemoResult() {
        guard report.runner.status == .completed, report.runner.acceptedTapCount == 2,
              intermediateImage != nil, finalImage != nil else { return }
        report.userConfirmedZeroSevenSeventySeven = true
    }
    func confirmControlResult() {
        guard demo != "calculator", report.runner.status == .completed, finalImage != nil else { return }
        report.userConfirmedControlResult = true
    }
}

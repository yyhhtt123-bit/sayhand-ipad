import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
import ImageIO
import CellUse
import UniformTypeIdentifiers

/// Platform adapter: native screenshots and HID delivery, independent of the
/// provider's decision policy. No network connection is created by this adapter.
@MainActor
public final class CellUseRuntime {
    public private(set) var snapshot: PhoneActionRunner.Snapshot
    public var onUpdate: ((PhoneActionRunner.Snapshot) -> Void)?
    public var onObservation: ((RemoteDisplayFrame, PhoneActionRunner.Snapshot) -> Void)?
    public var onEnded: (() -> Void)?
    /// App-launch hook supplied by the app target (paired app service).
    /// Receives the display name; throws when the app cannot be opened.
    public var onOpenApp: ((String) async throws -> Void)?
    /// Clipboard-paste hook supplied by the app target (stage text on the
    /// system clipboard, then Command-V). Receives the full text; throws
    /// when the paste cannot be delivered.
    public var onPasteText: ((String) async throws -> Void)?
    private var runner: PhoneActionRunner
    private let agent: any PhoneAgent
    private let session: DeviceSession
    private var agentTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var endedNotified = false
    private var latestFrame: RemoteDisplayFrame?
    private var currentInputReady = false
    private var launchFailed = false
    private var pasteFailed = false
    public var runID: UUID { snapshot.runID }
    public var active: Bool { runner.active || snapshot.status == .idle }

    public init(runID: UUID, session: DeviceSession, agent: any PhoneAgent,
                configuration: PhoneActionRunner.Configuration = .init()) {
        self.runner = PhoneActionRunner(runID: runID, configuration: configuration)
        self.snapshot = runner.snapshot
        self.session = session; self.agent = agent
    }

    public func start(at time: Double = ProcessInfo.processInfo.systemUptime) {
        guard runner.snapshot.status == .idle else { return }
        runner.start(at: time)
        publish()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                self.runner.tick(at: ProcessInfo.processInfo.systemUptime)
                self.publish()
                if !self.runner.active { self.finishIfNeeded(); return }
            }
        }
    }

    public func cancel(_ reason: String, notify: Bool = true) {
        runner.stop(reason)
        agentTask?.cancel(); watchdog?.cancel()
        publish()
        if notify { finishIfNeeded() }
    }

    public func receive(_ frame: RemoteDisplayFrame, inputReady: Bool) {
        guard runner.active, frame.metadata.generation.rawValue == session.id.rawValue else { return }
        latestFrame = frame
        currentInputReady = inputReady
        let now = ProcessInfo.processInfo.systemUptime
        let age = Date().timeIntervalSince(frame.metadata.receivedAt)
        let metadata = PhoneFrame(runID: runID, width: frame.image.width, height: frame.image.height,
                                  capturedAt: now - age, portrait: frame.metadata.orientation == .portrait)
        let request = runner.offer(metadata, inputReady: inputReady, now: now)
        publish()
        guard request else { finishIfNeeded(); return }
        guard let png = Self.encodePNG(frame) else { cancel("screenshotEncodingFailed"); return }
        runner.noteScreenshotBytes(png.count, observationID: metadata.id)
        onObservation?(frame, runner.snapshot)
        let observation = PhoneObservation(frame: metadata, screenshotPNG: png,
            decisionIndex: runner.snapshot.observations.count - 1,
            acceptedTapCount: runner.snapshot.acceptedTapCount, acceptedInputCount: runner.snapshot.acceptedInputCount)
        publish()
        agentTask = Task { [weak self, agent, observationFrame = frame] in
            do {
                let decision = try await agent.nextAction(for: observation)
                guard !Task.isCancelled, let self, self.runner.active else { return }
                if decision.action.isInput {
                    guard self.currentInputReady, let latest = self.latestFrame,
                          latest.metadata.orientation == .portrait,
                          latest.image.width == observation.frame.width,
                          latest.image.height == observation.frame.height,
                          (0...self.runner.configuration.maximumFrameAge).contains(Date().timeIntervalSince(latest.metadata.receivedAt)) else {
                        self.cancel("inputContextChanged"); return
                    }
                }
                // Stale-frame content guard (P1): a fresh frame is not
                // enough if its content moved on while the agent decided.
                // Disabled when maximumFrameChange == 1 (other demos).
                var frameGate: FrameChangeGate?
                if decision.action.isInput,
                   self.runner.configuration.maximumFrameChange < 1 {
                    let gate = FrameChangeGate(
                        observation: observationFrame, action: decision.action,
                        maximumChange: self.runner.configuration.maximumFrameChange)
                    frameGate = gate
                    guard let latest = self.latestFrame,
                          gate.frameUnchanged(latest: latest) else {
                        self.cancel("screenChangedDuringDecision"); return
                    }
                }
                let command = self.runner.resolve(decision, now: ProcessInfo.processInfo.systemUptime)
                self.publish()
                if let command {
                    do {
                        try await PhoneInputDelivery.deliver(command.action, contextIsValid: {
                            guard self.runner.active, self.currentInputReady, let latest = self.latestFrame else { return false }
                            guard latest.metadata.orientation == .portrait && latest.image.width == command.imageWidth &&
                                latest.image.height == command.imageHeight &&
                                (0...self.runner.configuration.maximumFrameAge).contains(Date().timeIntervalSince(latest.metadata.receivedAt)) else { return false }
                            // Re-check frame content once, before the first
                            // event is sent. Later checks run during/after
                            // our own input, which legitimately changes
                            // the screen (scrolling, the tap landing).
                            if let frameGate, !frameGate.deliveryChecked {
                                frameGate.deliveryChecked = true
                                guard frameGate.frameUnchanged(latest: latest) else {
                                    frameGate.deliveryFrameChanged = true
                                    return false
                                }
                            }
                            return true
                        }, send: { event in
                            if case let .openApp(name) = event {
                                guard let onOpenApp = self.onOpenApp else {
                                    throw PhoneInputDelivery.Failure.invalidAction
                                }
                                do { try await onOpenApp(name) }
                                catch { self.launchFailed = true; throw error }
                            } else if case let .pasteText(text) = event {
                                guard let onPasteText = self.onPasteText else {
                                    self.pasteFailed = true
                                    throw PhoneInputDelivery.Failure.invalidAction
                                }
                                do { try await onPasteText(text) }
                                catch { self.pasteFailed = true; throw error }
                            } else {
                                try await self.session.command(Self.nativeCommand(event, width: command.imageWidth, height: command.imageHeight))
                            }
                        })
                        guard !Task.isCancelled else { return }
                        self.runner.acknowledge(command: command.id, accepted: true, now: ProcessInfo.processInfo.systemUptime)
                    } catch {
                        if self.launchFailed {
                            self.launchFailed = false
                            self.cancel("appLaunchFailed")
                        } else if self.pasteFailed {
                            // Stop with a readable reason instead of
                            // retrying the paste or looping on it.
                            self.pasteFailed = false
                            self.cancel("pasteTextFailed")
                        } else if frameGate?.deliveryFrameChanged == true {
                            // Nothing was delivered; report the real reason
                            // instead of deliveryUncertainNoRetry.
                            self.cancel("screenChangedDuringDecision")
                        } else {
                            self.runner.acknowledge(command: command.id, accepted: false, now: ProcessInfo.processInfo.systemUptime)
                        }
                    }
                    self.publish()
                }
                self.finishIfNeeded()
            } catch {
                guard !Task.isCancelled, let self, self.runner.active else { return }
                self.cancel("agentFailed")
            }
        }
    }

    public func updateInputReadiness(_ ready: Bool) { currentInputReady = ready }

    public static func nativeCommand(_ event: PhoneInputEvent, width: Int, height: Int) -> DeviceCommand {
        func point(_ x: Double, _ y: Double) -> TargetPixelPoint {
            TargetPixelPoint(x: x * Double(width), y: y * Double(height))
        }
        switch event {
        case let .tap(x, y): return .tap(point(x, y))
        case let .touch(x, y, phase):
            let nativePhase: TouchPhase = switch phase { case .began: .began; case .moved: .moved; case .ended: .ended }
            return .touch(TouchCommand(contactID: 0, point: point(x, y), phase: nativePhase))
        case let .character(character): return .keyTap(.character(character), modifiers: [])
        case .home: return .buttonTap(.home)
        case .openApp: return .releaseAllInput // intercepted before nativeCommand
        case .pasteText: return .releaseAllInput // intercepted before nativeCommand
        case .releaseAll: return .releaseAllInput
        }
    }

    private func publish() { snapshot = runner.snapshot; onUpdate?(snapshot) }

    private func finishIfNeeded() {
        guard [.completed, .stopped].contains(runner.snapshot.status), !endedNotified else { return }
        endedNotified = true
        watchdog?.cancel(); agentTask?.cancel()
        onEnded?()
    }

    private static func encodePNG(_ frame: RemoteDisplayFrame) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData,
                UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, frame.image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// Compares the observation frame against the latest frame by a 16x16
/// grayscale fingerprint (mean absolute difference, 0...1). For a tap only
/// the target region is compared — a box 24% of the frame wide/high
/// centered on the tap point, clamped to the frame — so unrelated motion
/// elsewhere (clock, banners) does not cancel a still-valid tap; swipe and
/// type compare the full frame. Fails closed: an un-fingerprintable frame
/// counts as changed.
@MainActor
private final class FrameChangeGate {
    private let region: CGRect?
    private let maximumChange: Double
    private let observationFingerprint: [UInt8]?
    private var cachedLatest: (receivedAt: Date, fingerprint: [UInt8]?)?
    var deliveryChecked = false
    var deliveryFrameChanged = false

    init(observation: RemoteDisplayFrame, action: PhoneAction, maximumChange: Double) {
        self.maximumChange = maximumChange
        if case let .tap(x, y) = action {
            let half = 0.12
            let minX = max(0, x - half), maxX = min(1, x + half)
            let minY = max(0, y - half), maxY = min(1, y + half)
            region = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } else {
            region = nil
        }
        observationFingerprint = Self.fingerprint(image: observation.image, region: region)
    }

    func frameUnchanged(latest: RemoteDisplayFrame) -> Bool {
        guard let observationFingerprint else { return false }
        let latestFingerprint: [UInt8]?
        if let cachedLatest, cachedLatest.receivedAt == latest.metadata.receivedAt {
            latestFingerprint = cachedLatest.fingerprint
        } else {
            latestFingerprint = Self.fingerprint(image: latest.image, region: region)
            cachedLatest = (latest.metadata.receivedAt, latestFingerprint)
        }
        guard let latestFingerprint,
              latestFingerprint.count == observationFingerprint.count else { return false }
        let total = zip(observationFingerprint, latestFingerprint)
            .reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        let change = Double(total) / Double(observationFingerprint.count * 255)
        return change <= maximumChange
    }

    private static func fingerprint(image: CGImage, region: CGRect?) -> [UInt8]? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let source: CGImage
        if let region {
            let pixelRect = CGRect(x: region.minX * bounds.width,
                                   y: region.minY * bounds.height,
                                   width: region.width * bounds.width,
                                   height: region.height * bounds.height)
                .integral.intersection(bounds)
            guard pixelRect.width >= 1, pixelRect.height >= 1,
                  let cropped = image.cropping(to: pixelRect) else { return nil }
            source = cropped
        } else {
            source = image
        }
        var pixels = [UInt8](repeating: 0, count: 16 * 16)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base, width: 16, height: 16,
                                          bitsPerComponent: 8, bytesPerRow: 16,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(source, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        return drawn ? pixels : nil
    }
}

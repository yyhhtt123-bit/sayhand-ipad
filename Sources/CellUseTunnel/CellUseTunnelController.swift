#if os(iOS)
import Foundation
import Darwin
@preconcurrency import NetworkExtension

/// Host-app controller. Retain one instance per embedded provider identifier.
/// Starting the VPN does not establish pairing or a developer-service session.
@MainActor
public final class CellUseTunnelController {
    public let providerBundleIdentifier: String
    private var manager: NETunnelProviderManager?
    private var busy = false
    private var cancelled = false
    /// Changes only when an explicit connect starts our own tunnel. Reading
    /// the initial status alone misses profiles already running at cold launch.
    public private(set) var manualStartGeneration: UInt64 = 0

    public init(providerBundleIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
    }

    private var sharedRoute: ExistingLocalRoute.Route?
    public var usingExistingRoute: Bool { sharedRoute != nil }
    public var status: NEVPNStatus {
        if let sharedRoute { return ExistingLocalRoute.current() == sharedRoute ? .connected : .disconnected }
        return manager?.connection.status ?? .invalid
    }

    /// Free-account build: there is no embedded packet-tunnel extension and
    /// no Network Extension entitlement, so this never creates or starts a
    /// VPN profile of its own. It only adopts an already-running external
    /// loopback (LocalDevVPN) that provides the standard 10.7.0.1 route.
    /// Connect LocalDevVPN before calling this.
    public func connect(configuration: TunnelConfiguration = .standard,
                        displayName: String = "cell-use local connection",
                        confirmSwitch: @MainActor () async -> Bool = { false }) async throws {
        guard !busy else { throw TunnelError.operationInProgress }
        guard configuration == .standard else { throw TunnelError.invalidConfiguration }
        busy = true
        cancelled = false
        defer { busy = false }
        sharedRoute = nil
        // A route can need one settling interval right after LocalDevVPN
        // connects; verify twice before giving up.
        for attempt in 0..<2 {
            try checkCancellation()
            if let shared = await ExistingLocalRoute.verify() {
                try checkCancellation()
                sharedRoute = shared
                return
            }
            if attempt == 0 { try await Task.sleep(for: .milliseconds(500)) }
        }
        throw TunnelError.connectionStopped
    }

    private func reuseOwnProfile(_ manager: NETunnelProviderManager,
                                 matching configuration: TunnelConfiguration) async throws -> Bool {
        switch manager.connection.status {
        case .connected, .connecting, .reasserting:
            let tunnel = manager.protocolConfiguration as? NETunnelProviderProtocol
            guard tunnel?.providerBundleIdentifier == providerBundleIdentifier,
                  (try? TunnelConfiguration(providerValues: tunnel?.providerConfiguration)) == configuration
            else { throw TunnelError.configurationInUse }
            try await waitUntilConnected(manager)
            return true
        case .disconnecting: throw TunnelError.operationInProgress
        default: return false
        }
    }

    /// Free-account build: no own tunnel exists to renew. The external
    /// LocalDevVPN route is the user's to reconnect.
    public func renewStalledRoute(until deadline: ContinuousClock.Instant,
                                  eligible: @MainActor () -> Bool) async throws -> Bool {
        false
    }

    /// Free-account build: no own tunnel exists to recover.
    public func recoverInterruptedStart() async throws -> Bool {
        false
    }

    /// Stops only the profile selected by this controller, including pending startup.
    public func disconnect() {
        cancelled = true
        if sharedRoute != nil { sharedRoute = nil; return }
        manager?.connection.stopVPNTunnel()
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
    }

    private func waitUntilConnected(_ manager: NETunnelProviderManager,
                                    until limit: ContinuousClock.Instant? = nil,
                                    eligible: @MainActor () -> Bool = { true }) async throws {
        let clock = ContinuousClock()
        let deadline = limit ?? clock.now.advanced(by: .seconds(15))
        var sawStarting = false
        while clock.now < deadline {
            try checkCancellation()
            guard eligible() else { throw CancellationError() }
            switch manager.connection.status {
            case .connected: return
            case .connecting, .reasserting: sawStarting = true
            case .invalid, .disconnecting: throw TunnelError.connectionStopped
            case .disconnected:
                if sawStarting { throw TunnelError.connectionStopped }
            @unknown default: throw TunnelError.connectionStopped
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw TunnelError.connectionTimedOut
    }
}
#endif

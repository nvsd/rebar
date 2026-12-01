import AppKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Network
import Observation
import OSLog

/// Owns pairing and the connection that carries button presses.
@MainActor
@Observable
final class RemoteController {
    /// The state of the control connection to the paired TV.
    enum Connection: Equatable {
        case disconnected
        case connecting
        case connected
        case unreachable
        case needsPairing
    }

    enum PairingStep: Equatable {
        case choosing
        case connecting(String)
        case enteringCode(String, previousWasWrong: Bool)
        case verifying(String)
        case failed(String)
    }

    let browser = TVBrowser()

    private var store: PairedTVStore {
        didSet { store.save() }
    }
    var pairedTVs: [PairedTV] { store.tvs }
    var pairedTV: PairedTV? { store.activeTV }
    /// Service names of TVs whose certificate was refused, so choosing them offers to re-pair.
    private(set) var tvsNeedingPairing: Set<String> = []
    /// Non-nil while the pairing screen is showing.
    private(set) var pairing: PairingStep?
    private(set) var lastPressed: RemoteButton?
    private(set) var connection: Connection = .disconnected

    var isConnected: Bool { connection == .connected }

    /// A short line for the header under the TV's name.
    var connectionLabel: String {
        switch connection {
        case .disconnected: "Not connected"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .unreachable: "Can't reach TV"
        case .needsPairing: "Pair again to reconnect"
        }
    }

    private var pairingTask: Task<Void, Never>?
    private var codeContinuation: CheckedContinuation<String?, Never>?
    private var connectionTask: Task<Void, Never>?
    private var session: RemoteConnection?
    private var failedAttempts = 0
    private var observers: [NSObjectProtocol] = []
    private let pathMonitor = NWPathMonitor()
    private let log = Logger(subsystem: "com.zacknovosad.rebar", category: "remote")

    init() {
        store = PairedTVStore.load()
        watchForWakeAndNetworkChanges()
        connect()
    }

    func needsPairing(_ tv: PairedTV) -> Bool {
        tvsNeedingPairing.contains(tv.serviceName)
    }

    func pairedTV(matching found: FoundTV) -> PairedTV? {
        store.match(serviceName: found.name, resolvedHost: browser.addresses[found.name])
    }

    func menuTitle(for tv: PairedTV) -> String {
        store.menuTitle(for: tv)
    }

    func press(_ button: RemoteButton) {
        lastPressed = button
        log.debug("Pressed \(button.rawValue, privacy: .public) while \(String(describing: self.connection), privacy: .public)")
        guard let session, connection == .connected else {
            if connection != .connecting { reconnectNow() }
            return
        }
        switch button.action {
        case .key(let code): session.send(.key(code))
        case .openApp(let url): session.send(.openApp(url))
        }
    }

    // MARK: Connection

    /// Starts the connection loop if there's a paired TV and it isn't already running.
    func connect() {
        guard pairedTV != nil, connectionTask == nil else { return }
        connectionTask = Task { await connectionLoop() }
    }

    func disconnect() {
        connectionTask?.cancel()
        connectionTask = nil
        session = nil
        connection = .disconnected
    }

    /// Drops any current attempt and tries again straight away.
    func reconnectNow() {
        guard pairedTV != nil, connection != .needsPairing else { return }
        disconnect()
        failedAttempts = 0
        connect()
    }

    /// Switches the active remote connection to an already-paired TV without re-pairing.
    func selectTV(_ tv: PairedTV) {
        guard store.tvs.contains(where: { $0.serviceName == tv.serviceName }) else { return }
        if pairedTV?.serviceName == tv.serviceName {
            if connection == .disconnected || connection == .unreachable {
                reconnectNow()
            }
            return
        }
        disconnect()
        store.select(serviceName: tv.serviceName)
        failedAttempts = 0
        connect()
    }

    /// Switches to an already-paired TV picked from discovery, updating its host or Bonjour name if needed.
    func switchToPairedTV(_ tv: PairedTV, foundTV: FoundTV) {
        let resolvedHost = browser.addresses[foundTV.name].flatMap { $0.isEmpty ? nil : $0 }
        if tv.serviceName == tv.host, foundTV.name != tv.serviceName {
            store.promoteBonjourIdentity(for: tv.serviceName, newServiceName: foundTV.name, host: resolvedHost)
            if tvsNeedingPairing.remove(tv.serviceName) != nil {
                tvsNeedingPairing.insert(foundTV.name)
            }
        } else if let resolvedHost, resolvedHost != tv.host {
            store.updateHost(resolvedHost, forServiceName: tv.serviceName)
        }
        let updatedTV = store.match(serviceName: foundTV.name, resolvedHost: resolvedHost) ?? tv
        cancelPairing()
        selectTV(updatedTV)
    }

    private func connectionLoop() async {
        while !Task.isCancelled, let tv = pairedTV {
            connection = failedAttempts >= 2 ? .unreachable : .connecting
            do {
                let host = try await hostForNextAttempt(tv)
                if Task.isCancelled { break }
                let identity = try await ClientIdentity.load()
                if Task.isCancelled { break }
                let session = RemoteConnection()
                self.session = session
                log.info("Connecting to \(tv.displayName, privacy: .public) at \(host, privacy: .public)")
                try await session.run(host: host, identity: identity) { [weak self] in
                    await self?.didBecomeReady(for: session, serviceName: tv.serviceName)
                }
            } catch is CancellationError {
                break
            } catch is NIOSSLError where failedAttempts >= 1 && !Task.isCancelled {
                // The TV keeps refusing Rebar's certificate, which happens when it forgets the pairing.
                log.error("TLS refused while connecting; the TV may have forgotten this Mac")
                session = nil
                tvsNeedingPairing.insert(tv.serviceName)
                connection = .needsPairing
                connectionTask = nil
                return
            } catch {
                log.error("Connection to \(tv.displayName, privacy: .public) ended: \(String(reflecting: error), privacy: .public)")
            }
            // A cancelled loop has been replaced by a newer one, so it must not touch shared state.
            if Task.isCancelled { break }
            session = nil
            failedAttempts += 1
            connection = failedAttempts >= 2 ? .unreachable : .connecting
            let delay = min(pow(2, Double(failedAttempts - 1)), 30)
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    private func didBecomeReady(for session: RemoteConnection, serviceName: String) {
        guard self.session === session else { return }
        failedAttempts = 0
        tvsNeedingPairing.remove(serviceName)
        connection = .connected
    }

    /// Uses the saved address first, then asks Bonjour in case the TV's address changed.
    private func hostForNextAttempt(_ tv: PairedTV) async throws -> String {
        guard failedAttempts > 0, tv.serviceName != tv.host else { return tv.host }
        let service = NWEndpoint.service(name: tv.serviceName, type: TVBrowser.serviceType, domain: "local.", interface: nil)
        guard let host = try? await TVBrowser.resolveHost(service) else { return tv.host }
        if !Task.isCancelled, host != tv.host {
            log.info("\(tv.displayName, privacy: .public) moved to \(host, privacy: .public)")
            store.updateHost(host, forServiceName: tv.serviceName)
        }
        return host
    }

    private func watchForWakeAndNetworkChanges() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reconnectNow() }
        })
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self, self.connection == .unreachable else { return }
                self.reconnectNow()
            }
        }
        pathMonitor.start(queue: .main)
    }

    // MARK: Pairing

    func showPairing() {
        pairing = .choosing
        browser.start()
    }

    func pair(with tv: FoundTV) {
        pairingTask?.cancel()
        pairing = .connecting(tv.name)
        pairingTask = Task { await runPairing(serviceName: tv.name) { try await TVBrowser.resolveHost(tv.endpoint) } }
    }

    /// For when the TV doesn't show up in the list.
    func pair(withAddress address: String) {
        let host = address.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        pairingTask?.cancel()
        pairing = .connecting(host)
        pairingTask = Task { await runPairing(serviceName: host) { host } }
    }

    /// Starts pairing again for an already-known TV that forgot this Mac.
    func rePair(_ tv: PairedTV) {
        pairingTask?.cancel()
        pairing = .connecting(tv.displayName)
        pairingTask = Task {
            await runPairing(serviceName: tv.serviceName, label: tv.displayName) {
                if tv.serviceName != tv.host {
                    let service = NWEndpoint.service(name: tv.serviceName, type: TVBrowser.serviceType, domain: "local.", interface: nil)
                    if let host = try? await TVBrowser.resolveHost(service) {
                        return host
                    }
                }
                return tv.host
            }
        }
    }

    func submitCode(_ code: String) {
        guard case .enteringCode(let name, _) = pairing else { return }
        pairing = .verifying(name)
        codeContinuation?.resume(returning: code)
        codeContinuation = nil
    }

    func cancelPairing() {
        codeContinuation?.resume(returning: nil)
        codeContinuation = nil
        pairingTask?.cancel()
        pairingTask = nil
        browser.stop()
        pairing = nil
    }

    func backToList() {
        codeContinuation?.resume(returning: nil)
        codeContinuation = nil
        pairingTask?.cancel()
        browser.start()
        pairing = .choosing
    }

    func forgetTV(_ tv: PairedTV? = nil) {
        guard let target = tv ?? pairedTV else { return }
        let wasActive = target.serviceName == pairedTV?.serviceName
        if wasActive {
            disconnect()
        }
        tvsNeedingPairing.remove(target.serviceName)
        store.remove(serviceName: target.serviceName)
        if store.tvs.isEmpty {
            // Only reset the shared certificate once no paired TVs remain.
            ClientIdentity.reset()
        } else if wasActive {
            failedAttempts = 0
            connect()
        }
    }

    private func runPairing(serviceName: String, label: String? = nil, resolve: () async throws -> String) async {
        let promptName = label ?? serviceName
        var host = "?"
        do {
            host = try await resolve()
            log.info("Pairing with \(serviceName, privacy: .public) at \(host, privacy: .public)")
            let identity = try await ClientIdentity.load()
            let clientName = Host.current().localizedName ?? "Mac"
            let tvName = try await PairingSession.pair(host: host, identity: identity, clientName: clientName) { [weak self] previousWasWrong in
                await self?.waitForCode(name: promptName, previousWasWrong: previousWasWrong)
            }
            disconnect()
            let newTV = PairedTV(serviceName: serviceName, displayName: tvName ?? serviceName, host: host)
            store.addOrUpdate(newTV, activate: true)
            tvsNeedingPairing.remove(serviceName)
            if let activeServiceName = store.activeServiceName {
                tvsNeedingPairing.remove(activeServiceName)
            }
            failedAttempts = 0
            connect()
            log.info("Paired with \(serviceName, privacy: .public) at \(host, privacy: .public)")
            pairing = nil
            browser.stop()
        } catch PairingSession.PairingError.cancelled {
            return
        } catch is CancellationError {
            return
        } catch {
            log.error("Pairing with \(serviceName, privacy: .public) at \(host, privacy: .public) failed: \(String(reflecting: error), privacy: .public)")
            if pairing != nil { pairing = .failed(Self.describe(error, tvName: promptName)) }
        }
    }

    /// Turns low-level network errors into something a person can act on.
    private static func describe(_ error: Error, tvName: String) -> String {
        switch error {
        case is NIOConnectionError, is ChannelError, is IOError, is NWError, is TVBrowser.ResolveError, is TLSConnection.ConnectionError:
            "Couldn't reach \(tvName). Make sure it's turned on and connected to the same network as this Mac."
        case is NIOSSLError:
            "\(tvName) refused the secure connection. Try again, and if it keeps happening, restart the TV."
        default:
            error.localizedDescription
        }
    }

    private func waitForCode(name: String, previousWasWrong: Bool) async -> String? {
        await withCheckedContinuation { continuation in
            codeContinuation = continuation
            pairing = .enteringCode(name, previousWasWrong: previousWasWrong)
        }
    }
}

import Foundation
import Network

/// Carries UDP for the PC: one instance per association (SOCKS5 command 0x83 on a
/// USB stream). Reads frames from the PC (UdpFrame), sends each datagram as real
/// UDP over cellular, and frames the replies back. Like TCP, every outbound
/// socket is pinned to the cellular interface.
final class UdpRelaySession {
    /// Private SOCKS5 command: "turn this stream into a framed UDP stream".
    static let command: UInt8 = 0x83
    /// Associations at once (tun2socks opens one per UDP flow).
    static let maxSessions = 512
    /// Destinations per association; the least recently used is dropped beyond this.
    static let maxDestinations = 64
    static let idleTimeout: UInt64 = 60
    private static let maxPendingPerDestination = 32

    private static let flagLock = NSLock()
    private static var enabledFlag = true
    private static var anyInterfaceFlag = false

    /// The app's "Allow UDP" switch.
    static var isEnabled: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return enabledFlag }
        set { flagLock.lock(); enabledFlag = newValue; flagLock.unlock() }
    }

    /// Only the CI test sets this (there is no cellular radio on the build Mac).
    /// The app never does: its UDP always goes out over cellular only.
    static var allowAnyInterfaceForTesting: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return anyInterfaceFlag }
        set { flagLock.lock(); anyInterfaceFlag = newValue; flagLock.unlock() }
    }

    var onClose: (() -> Void)?

    private final class Flow {
        let destination: UdpFrame.Destination
        var connection: NWConnection?
        var ready = false
        var triedSynthesis = false
        var pending: [Data] = []
        var lastUsed = DispatchTime.now()
        init(destination: UdpFrame.Destination) { self.destination = destination }
    }

    private let client: NWConnection
    private let queue: DispatchQueue
    private let stats: ProxyStats
    private let log: (String) -> Void
    private var buffer: [UInt8]
    private var flows: [UdpFrame.Destination: Flow] = [:]
    private var closed = false
    private var started = false
    private var lastActivity = DispatchTime.now()

    init(client: NWConnection, queue: DispatchQueue, stats: ProxyStats, log: @escaping (String) -> Void, leftover: [UInt8]) {
        self.client = client
        self.queue = queue
        self.stats = stats
        self.log = log
        self.buffer = leftover
    }

    /// Call on `queue` after the success reply has been sent.
    func start() {
        guard !closed else { return }
        started = true
        stats.udpOpened()
        scheduleIdleCheck()
        processBuffer()
    }

    func cancel() {
        close()
    }

    // MARK: - From the PC

    private func processBuffer() {
        guard !closed else { return }
        let result = UdpFrame.extract(from: &buffer)
        for datagram in result.frames {
            send(datagram)
        }
        if result.malformed {
            log("UDP: malformed frame from the PC; closing that UDP session.")
            close()
            return
        }
        readMore()
    }

    private func readMore() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.lastActivity = .now()
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.processBuffer()
        }
    }

    private func send(_ datagram: UdpFrame.Datagram) {
        let flow = flows[datagram.destination] ?? openFlow(datagram.destination)
        guard let flow = flow else { return }
        flow.lastUsed = .now()
        let content = Data(datagram.payload)
        stats.addUp(content.count)
        if flow.ready, let connection = flow.connection {
            connection.send(content: content, completion: .contentProcessed { _ in })
        } else if flow.pending.count < Self.maxPendingPerDestination {
            flow.pending.append(content)
        }
    }

    // MARK: - Out over cellular

    private func openFlow(_ destination: UdpFrame.Destination) -> Flow? {
        guard let port = NWEndpoint.Port(rawValue: destination.port), destination.port != 0 else { return nil }
        if flows.count >= Self.maxDestinations,
           let oldest = flows.values.min(by: { $0.lastUsed.uptimeNanoseconds < $1.lastUsed.uptimeNanoseconds }) {
            drop(oldest)
        }
        let flow = Flow(destination: destination)
        flows[destination] = flow

        switch destination.address {
        case .ipv4(let bytes):
            guard let v4 = IPv4Address(Data(bytes)) else { flows[destination] = nil; return nil }
            if Nat64.shared.preferSynthesis, let v6 = Nat64.shared.synthesize(v4) {
                flow.triedSynthesis = true
                connect(flow, host: .ipv6(v6), port: port)
            } else {
                connect(flow, host: .ipv4(v4), port: port)
            }
        case .ipv6(let bytes):
            guard let v6 = IPv6Address(Data(bytes)) else { flows[destination] = nil; return nil }
            connect(flow, host: .ipv6(v6), port: port)
        case .name(let name):
            connect(flow, host: NWEndpoint.Host(name), port: port)
        }
        return flow
    }

    private func connect(_ flow: Flow, host: NWEndpoint.Host, port: NWEndpoint.Port) {
        let parameters = NWParameters.udp
        if !Self.allowAnyInterfaceForTesting {
            // The whole point of the app: only ever use the cellular radio.
            parameters.requiredInterfaceType = .cellular
            parameters.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .loopback]
        }
        parameters.preferNoProxies = true
        let connection = NWConnection(host: host, port: port, using: parameters)
        flow.connection = connection
        flow.ready = false

        connection.stateUpdateHandler = { [weak self, weak flow, weak connection] state in
            guard let self = self, !self.closed, let flow = flow, let connection = connection,
                  flow.connection === connection else { return }
            switch state {
            case .ready:
                flow.ready = true
                let queued = flow.pending
                flow.pending.removeAll()
                for content in queued {
                    connection.send(content: content, completion: .contentProcessed { _ in })
                }
                self.receive(on: connection, for: flow)
            case .waiting(let error), .failed(let error):
                // On IPv6-only cellular, IPv4 needs the carrier's NAT64 (see Nat64.swift).
                if case .ipv4(let bytes) = flow.destination.address, !flow.triedSynthesis, Self.isNoRoute(error),
                   let v4 = IPv4Address(Data(bytes)), let v6 = Nat64.shared.synthesize(v4),
                   let port = NWEndpoint.Port(rawValue: flow.destination.port) {
                    flow.triedSynthesis = true
                    connection.cancel()
                    self.connect(flow, host: .ipv6(v6), port: port)
                } else {
                    self.drop(flow)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection, for flow: Flow) {
        connection.receiveMessage { [weak self, weak flow, weak connection] data, _, _, error in
            guard let self = self, !self.closed, let flow = flow, let connection = connection,
                  flow.connection === connection else { return }
            if let data = data, !data.isEmpty {
                flow.lastUsed = .now()
                self.lastActivity = .now()
                if flow.triedSynthesis { Nat64.shared.synthesisWorked() }
                self.deliver(UdpFrame.Datagram(destination: flow.destination, payload: Array(data)))
            }
            if error == nil {
                self.receive(on: connection, for: flow)
            } else {
                self.drop(flow)
            }
        }
    }

    // MARK: - Back to the PC

    private func deliver(_ datagram: UdpFrame.Datagram) {
        guard let frame = UdpFrame.encode(datagram) else { return }
        stats.addDown(datagram.payload.count)
        client.send(content: Data(frame), completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.closed else { return }
            if error != nil { self.close() }
        })
    }

    // MARK: - Housekeeping

    private func drop(_ flow: Flow) {
        flow.connection?.cancel()
        flow.connection = nil
        if flows[flow.destination] === flow {
            flows[flow.destination] = nil
        }
    }

    private func scheduleIdleCheck() {
        queue.asyncAfter(deadline: .now() + .seconds(15)) { [weak self] in
            guard let self = self, !self.closed else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let limit = Self.idleTimeout * 1_000_000_000
            if now - self.lastActivity.uptimeNanoseconds > limit {
                self.close()
                return
            }
            for flow in Array(self.flows.values) where now - flow.lastUsed.uptimeNanoseconds > limit {
                self.drop(flow)
            }
            self.scheduleIdleCheck()
        }
    }

    private static func isNoRoute(_ error: NWError) -> Bool {
        if case .posix(let code) = error {
            return code == .ENETDOWN || code == .ENETUNREACH || code == .EHOSTUNREACH
        }
        return false
    }

    private func close() {
        guard !closed else { return }
        closed = true
        for flow in flows.values { flow.connection?.cancel() }
        flows.removeAll()
        client.cancel()
        if started { stats.udpClosed() }
        let callback = onClose
        onClose = nil
        callback?()
    }
}

import CryptoKit
import Foundation
import Network

/// The short code a user reads off the host and types on the client.
///
/// It is not a password protecting an account, it is a one-session secret that
/// both ends turn into the same TLS pre-shared key. Anything that cannot derive
/// that key cannot complete the handshake, so an unpaired machine on the same
/// network never gets as far as receiving a frame.
///
/// The length is what makes it safe. A handshake gives an attacker something to
/// check guesses against in private, so the code has to survive unlimited
/// guessing, which six digits did not. Twelve characters from this alphabet is
/// about 59 bits.
public enum PairingCode {
    public static let length = 12

    /// No 0/O, 1/I/L or U, so nothing on the host's screen can be misread.
    static let alphabet = "23456789ABCDEFGHJKMNPQRSTVWXYZ"

    public static func random() -> String {
        // randomElement() draws from the system's cryptographic generator.
        formatted(String((0..<length).map { _ in alphabet.randomElement()! }))
    }

    /// Strips whatever a person adds or gets wrong while typing: case, spaces,
    /// dashes, and characters no code contains.
    static func normalized(_ input: String) -> String {
        String(input.uppercased().filter(alphabet.contains).prefix(length))
    }

    /// Groups of four, for reading aloud and typing: `ABCD-EFGH-JKMN`.
    public static func formatted(_ input: String) -> String {
        let code = Array(normalized(input))
        return stride(from: 0, to: code.count, by: 4)
            .map { String(code[$0..<min($0 + 4, code.count)]) }
            .joined(separator: "-")
    }

    public static func isComplete(_ input: String) -> Bool {
        normalized(input).count == length
    }

    /// Derives the shared key. The prefix keeps this key distinct from anything
    /// else the same characters might be used for.
    static func preSharedKey(for code: String) -> Data {
        Data(SHA256.hash(data: Data("encore-pairing-v2:\(normalized(code))".utf8)))
    }
}

public enum StreamTransport {
    /// Bonjour service type both ends use to find each other.
    public static let serviceType = "_encore._tcp"

    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256, which Apple's enum does not name.
    ///
    /// Network framework only does pre-shared keys over TLS 1.2, and left to
    /// itself picks a suite whose keys come from the code alone, so learning the
    /// code later would unlock a recording made earlier. The ECDHE half adds a
    /// throwaway key per connection, which prevents that.
    static let cipherSuite = tls_ciphersuite_t(rawValue: 0xCCAC)!

    static func parameters(pairingCode: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = PairingCode.preSharedKey(for: pairingCode)
        let identity = Data("encore".utf8)

        key.withUnsafeBytes { keyBytes in
            identity.withUnsafeBytes { identityBytes in
                sec_protocol_options_add_pre_shared_key(
                    tls.securityProtocolOptions,
                    DispatchData(bytes: keyBytes) as __DispatchData,
                    DispatchData(bytes: identityBytes) as __DispatchData)
            }
        }
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions, cipherSuite)

        let tcp = NWProtocolTCP.Options()
        // Nagle's algorithm holds small writes back to batch them, which is
        // exactly wrong here: a frame delayed to save a packet is a frame late.
        tcp.noDelay = true
        tcp.connectionTimeout = 5

        return NWParameters(tls: tls, tcp: tcp)
    }
}

// MARK: - Host

/// Advertises the host over Bonjour and streams frames to one paired client.
public final class StreamServer {
    /// How many sends may be outstanding before frames start being dropped.
    ///
    /// A queue is latency: every frame waiting behind another is a frame the
    /// viewer sees late. Better to discard and show the newest.
    private static let maxInFlight = 2

    /// How long a machine gets to prove it has the code before being hung up on.
    static let handshakeTimeout: TimeInterval = 5

    /// Enough for a few honest retries, few enough not to run out of sockets.
    private static let maxPending = 16

    private let pairingCode: String
    private let serviceName: String?
    private let queue = DispatchQueue(label: "com.encore.server")

    /// Marks `queue` so code can tell whether it is already running on it.
    ///
    /// Callbacks like `onClientConnected` fire on `queue`, and handlers
    /// reasonably want to ask whether a client is connected or to stop the
    /// server. Both used `queue.sync`, which traps instantly when called from
    /// the queue itself. Rather than making every caller remember that, the two
    /// accessors below run inline when already on the queue.
    private static let queueKey = DispatchSpecificKey<Void>()

    private func onQueue<T>(_ work: () -> T) -> T {
        DispatchQueue.getSpecific(key: Self.queueKey) != nil ? work() : queue.sync(execute: work)
    }

    private var listener: NWListener?
    /// The paired client. Only ever set once a handshake has completed.
    private var connection: NWConnection?
    /// Connections that have not proved they have the code yet.
    private var pending: [NWConnection] = []
    private var inFlight = 0

    /// Frames discarded because the link could not keep up.
    public private(set) var droppedFrames = 0

    /// Called when a frame is dropped. The host should force a keyframe on the
    /// next encode: HEVC frames reference earlier ones, so a gap corrupts the
    /// picture until a self-contained frame arrives.
    public var onFrameDropped: (() -> Void)?
    public var onClientConnected: (() -> Void)?
    public var onClientDisconnected: ((Error?) -> Void)?
    public var onError: ((Error) -> Void)?

    /// - Parameter serviceName: Name to advertise over Bonjour, or nil to listen
    ///   without being discoverable.
    public init(pairingCode: String, serviceName: String?) {
        self.pairingCode = pairingCode
        self.serviceName = serviceName
        queue.setSpecific(key: Self.queueKey, value: ())
    }

    public func start(completion: @escaping (Error?) -> Void) {
        do {
            let listener = try NWListener(using: StreamTransport.parameters(pairingCode: pairingCode))
            if let serviceName {
                listener.service = NWListener.Service(name: serviceName,
                                                      type: StreamTransport.serviceType)
            }
            // Reported exactly once. Previously only .ready and .failed were
            // handled, so a listener stuck in .waiting never reported anything
            // and the host looked started while nothing was accepting
            // connections. The display was already created by then, so it sat
            // there as a phantom screen.
            var reported = false
            listener.stateUpdateHandler = { [weak self] state in
                guard !reported else { return }
                switch state {
                case .ready:
                    reported = true
                    completion(nil)
                case .failed(let error):
                    reported = true
                    completion(error)
                    self?.onError?(error)
                case .waiting(let error):
                    // A local listener that cannot bind is usually Local Network
                    // permission being refused, which otherwise fails silently.
                    reported = true
                    completion(error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.adopt(connection)
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            completion(error)
        }
    }

    /// Port the listener ended up on, once ready. Useful for connecting directly
    /// when Bonjour discovery is not wanted, such as a loopback test.
    public var port: UInt16? { listener?.port?.rawValue }

    private func adopt(_ incoming: NWConnection) {
        // One client for now. A second would need its own virtual display
        // anyway, which macOS does not currently allow in a single process.
        guard connection == nil, pending.count < Self.maxPending else {
            incoming.cancel()
            return
        }
        // Not `connection` yet. Claiming the only slot before the handshake let
        // any machine on the network lock the real client out by connecting and
        // saying nothing.
        pending.append(incoming)
        incoming.stateUpdateHandler = { [weak self, weak incoming] state in
            guard let self, let incoming else { return }
            switch state {
            case .ready:
                pending.removeAll { $0 === incoming }
                guard connection == nil else { return incoming.cancel() }
                connection = incoming
                onClientConnected?()
            case .failed(let error):
                drop(incoming, error: error)
                incoming.cancel()
            case .cancelled:
                drop(incoming, error: nil)
            default:
                break
            }
        }
        incoming.start(queue: queue)

        queue.asyncAfter(deadline: .now() + Self.handshakeTimeout) { [weak self, weak incoming] in
            guard let self, let incoming, pending.contains(where: { $0 === incoming }) else { return }
            incoming.cancel()
        }
    }

    /// Forgets a connection, reporting it only if it was the paired client. A
    /// stranger failing to pair is not a client disconnecting.
    private func drop(_ dropped: NWConnection, error: Error?) {
        pending.removeAll { $0 === dropped }
        guard connection === dropped else { return }
        connection = nil
        onClientDisconnected?(error)
    }

    public var isConnected: Bool {
        onQueue { connection?.state == .ready }
    }

    /// Sends a message, dropping it if the link is already behind.
    ///
    /// Parameter sets are never dropped: without them the client cannot decode
    /// anything at all, so they are worth waiting for.
    public func send(_ message: StreamMessage) {
        queue.async { [weak self] in
            guard let self, let connection, connection.state == .ready else { return }

            if case .frame = message, inFlight >= Self.maxInFlight {
                droppedFrames += 1
                onFrameDropped?()
                return
            }

            inFlight += 1
            connection.send(content: message.encoded(),
                            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                queue.async { self.inFlight -= 1 }
                if let error { self.onError?(error) }
            })
        }
    }

    public func stop() {
        onQueue {
            connection?.cancel()
            connection = nil
            pending.forEach { $0.cancel() }
            pending.removeAll()
            listener?.cancel()
            listener = nil
        }
    }
}

// MARK: - Client

/// Finds a host over Bonjour, pairs with it, and receives frames.
public final class StreamClient {
    private let pairingCode: String
    private let queue = DispatchQueue(label: "com.encore.client")

    // Same reentrancy trap as the server: drainBuffer calls disconnect() on a
    // malformed message, and drainBuffer already runs on this queue.
    private static let queueKey = DispatchSpecificKey<Void>()

    private func onQueue<T>(_ work: () -> T) -> T {
        DispatchQueue.getSpecific(key: Self.queueKey) != nil ? work() : queue.sync(execute: work)
    }

    private var browser: NWBrowser?
    /// The host that accepted the code. Only set once a handshake has completed.
    private var connection: NWConnection?
    /// Hosts being tried. More than one, because macOS can go on listing a host
    /// that has gone, and only the handshake shows which is alive and has the code.
    private var candidates: [NWConnection] = []
    /// TCP delivers a byte stream with no message boundaries, so partial
    /// messages accumulate here until a whole one is available.
    private var buffer = Data()

    public var onMessage: ((StreamMessage) -> Void)?
    public var onConnected: (() -> Void)?
    /// The paired host went away. Not called for hosts that never paired.
    public var onDisconnected: ((Error?) -> Void)?
    public var onError: ((Error) -> Void)?
    /// Reports hosts as Bonjour finds them, for a picker.
    public var onHostsChanged: (([NWBrowser.Result]) -> Void)?

    public init(pairingCode: String) {
        self.pairingCode = pairingCode
        queue.setSpecific(key: Self.queueKey, value: ())
    }

    /// Starts looking for hosts on the local network.
    public func browse() {
        let browser = NWBrowser(for: .bonjour(type: StreamTransport.serviceType, domain: nil),
                                using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.onHostsChanged?(Array(results))
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.onError?(error) }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    /// Tries a host. May be called for several; the first to pair wins and the
    /// rest are dropped. One that cannot pair may never report failing, so the
    /// caller needs its own time limit.
    public func connect(to endpoint: NWEndpoint) {
        let candidate = NWConnection(to: endpoint,
                                     using: StreamTransport.parameters(pairingCode: pairingCode))
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            guard let self, let candidate else { return }
            switch state {
            case .ready:
                guard connection == nil else { return candidate.cancel() }
                connection = candidate
                candidates.filter { $0 !== candidate }.forEach { $0.cancel() }
                candidates.removeAll()
                // Left running, it would go on offering hosts to a paired client.
                browser?.cancel()
                browser = nil
                onConnected?()
                receive()
            case .failed(let error):
                drop(candidate, error: error)
            case .cancelled:
                drop(candidate, error: nil)
            default:
                break
            }
        }
        onQueue {
            guard connection == nil else { return }
            candidates.append(candidate)
            candidate.start(queue: queue)
        }
    }

    private func drop(_ dropped: NWConnection, error: Error?) {
        candidates.removeAll { $0 === dropped }
        guard connection === dropped else { return }
        connection = nil
        onDisconnected?(error)
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                buffer.append(data)
                drainBuffer()
            }
            if let error {
                onError?(error)
                return
            }
            if isComplete {
                connection?.cancel()
                return
            }
            receive()
        }
    }

    private func drainBuffer() {
        do {
            while let message = try StreamMessage.decode(from: &buffer) {
                onMessage?(message)
            }
        } catch {
            // A malformed message means the stream is no longer trustworthy,
            // since every following message is framed relative to this one.
            onError?(error)
            disconnect()
        }
    }

    public func disconnect() {
        onQueue {
            // Cleared by drop() once cancelled, so the disconnect is reported.
            connection?.cancel()
            candidates.forEach { $0.cancel() }
            candidates.removeAll()
            browser?.cancel()
            browser = nil
            buffer.removeAll()
        }
    }
}

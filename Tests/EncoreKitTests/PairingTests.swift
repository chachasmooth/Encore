import Foundation
import Network
import XCTest
@testable import EncoreKit

final class PairingCodeTests: XCTestCase {
    func testRandomCodesAreCompleteAndDistinct() {
        let codes = (0..<200).map { _ in PairingCode.random() }
        XCTAssertTrue(codes.allSatisfy(PairingCode.isComplete))
        XCTAssertEqual(Set(codes).count, codes.count)
    }

    func testTypingIsForgiving() {
        XCTAssertEqual(PairingCode.formatted("abcd efgh jkmn"), "ABCD-EFGH-JKMN")
        XCTAssertEqual(PairingCode.formatted("ABCD-"), "ABCD", "a trailing dash would make backspace stick")
        XCTAssertEqual(PairingCode.formatted("ABCD-EFGH-JKMN99"), "ABCD-EFGH-JKMN")
        XCTAssertFalse(PairingCode.isComplete("428913"), "six digit codes must no longer be accepted")
        XCTAssertEqual(PairingCode.preSharedKey(for: "abcdefghjkmn"),
                       PairingCode.preSharedKey(for: "ABCD-EFGH-JKMN"))
    }
}

/// Real handshakes over loopback. No display or permission is involved.
final class PairingHandshakeTests: XCTestCase {
    private let code = "ABCD-EFGH-JKMN"
    private var server: StreamServer!
    private var port: NWEndpoint.Port!

    override func setUpWithError() throws {
        // Not advertised: macOS can keep listing a test host after it exits, and
        // a real Encore on the network would then try to join it.
        server = StreamServer(pairingCode: code, serviceName: nil)
        let ready = expectation(description: "listening")
        server.start { error in
            XCTAssertNil(error)
            ready.fulfill()
        }
        wait(for: [ready], timeout: 5)
        port = try XCTUnwrap(server.port.flatMap(NWEndpoint.Port.init(rawValue:)))
    }

    override func tearDown() { server.stop() }

    private func connection(_ parameters: NWParameters) -> NWConnection {
        NWConnection(host: "127.0.0.1", port: port, using: parameters)
    }

    func testRightCodeConnectsWithForwardSecrecy() throws {
        let client = connection(StreamTransport.parameters(pairingCode: code))
        defer { client.cancel() }
        let ready = expectation(description: "paired")
        client.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        client.start(queue: .global())
        wait(for: [ready], timeout: 5)

        let tls = try XCTUnwrap(client.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
        XCTAssertEqual(sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata),
                       StreamTransport.cipherSuite)
    }

    func testWrongCodeIsRefused() {
        let client = connection(StreamTransport.parameters(pairingCode: "ZZZZ-ZZZZ-ZZZZ"))
        defer { client.cancel() }
        let paired = expectation(description: "paired")
        paired.isInverted = true
        client.stateUpdateHandler = { if case .ready = $0 { paired.fulfill() } }
        client.start(queue: .global())
        wait(for: [paired], timeout: 2)
        XCTAssertFalse(server.isConnected)
    }

    func testSilentConnectionNeitherBlocksPairingNorLingers() {
        let silent = connection(.tcp)
        defer { silent.cancel() }
        let open = expectation(description: "silent connection open")
        let hungUp = expectation(description: "silent connection closed by host")
        silent.stateUpdateHandler = { if case .ready = $0 { open.fulfill() } }
        silent.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in hungUp.fulfill() }
        silent.start(queue: .global())
        wait(for: [open], timeout: 2)

        let client = StreamClient(pairingCode: code)
        defer { client.disconnect() }
        let paired = expectation(description: "paired")
        client.onConnected = { paired.fulfill() }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port))
        wait(for: [paired], timeout: 3)
        wait(for: [hungUp], timeout: StreamServer.handshakeTimeout + 2)
        XCTAssertTrue(server.isConnected, "dropping the stranger must not drop the client")
    }

    /// Runs a session until it disconnects and returns the last thing it said.
    private func lastStatus(code: String, onConnected: @escaping () -> Void = {}) -> String? {
        let session = ClientSession(pairingCode: code)
        session.pairingTimeout = 1
        let lock = NSLock()
        var last: String?
        let ended = expectation(description: "session ended")
        session.onStatus = { text in lock.lock(); last = text; lock.unlock() }
        session.onConnected = onConnected
        session.onDisconnected = { _ in
            session.onDisconnected = nil
            ended.fulfill()
        }
        session.connect(to: .hostPort(host: "127.0.0.1", port: port))
        wait(for: [ended], timeout: 5)
        lock.lock(); defer { lock.unlock() }
        return last
    }

    func testWrongCodeSaysSo() {
        let status = lastStatus(code: "ZZZZ-ZZZZ-ZZZZ")
        XCTAssertTrue(status?.hasPrefix("Couldn't pair. Check the code") == true, status ?? "nothing")
    }

    func testHostStoppingSaysSo() {
        let status = lastStatus(code: code) { [server] in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { server?.stop() }
        }
        XCTAssertEqual(status, "The other Mac stopped sharing.")
    }

    func testFindsTheRightHostAmongDeadAndUnrelatedOnes() {
        let other = StreamServer(pairingCode: "ZZZZ-ZZZZ-ZZZZ", serviceName: nil)
        defer { other.stop() }
        let ready = expectation(description: "other host listening")
        other.start { _ in ready.fulfill() }
        wait(for: [ready], timeout: 5)

        let session = ClientSession(pairingCode: code)
        defer { session.stop() }
        let paired = expectation(description: "paired")
        session.onConnected = { paired.fulfill() }
        // Nothing listens on port 1. The real host comes last, since the bug was
        // committing to whichever came first.
        for port in [1, NWEndpoint.Port(rawValue: other.port!)!, port!] {
            session.connect(to: .hostPort(host: "127.0.0.1", port: port))
        }
        wait(for: [paired], timeout: 3)
        XCTAssertTrue(server.isConnected)
        XCTAssertFalse(other.isConnected)
    }
}

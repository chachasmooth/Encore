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
        server = StreamServer(pairingCode: code, serviceName: "Encore Tests")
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
}

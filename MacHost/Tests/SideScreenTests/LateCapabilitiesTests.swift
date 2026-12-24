import XCTest
import Network
@testable import SideScreen

final class LateCapabilitiesTests: XCTestCase {
    func testCapabilitiesAfterLegacyConfigRenegotiate() async throws {
        try await exercise(preparationDelay: 0, capabilitiesDelay: 0.6)
    }
    func testCapabilitiesDuringAsyncPreparationDiscardStaleResult() async throws {
        try await exercise(preparationDelay: 0.6, capabilitiesDelay: 0.45)
    }
    private func exercise(preparationDelay: Double, capabilitiesDelay: Double) async throws {
        let server = StreamingServer(port: 0)
        let fallback = expectation(description: "legacy fallback preparation")
        let negotiated = expectation(description: "late renderer and decoder limits applied")
        let queue = DispatchQueue(label: "late.capabilities.test")
        server.onStreamPreparationRequested = { _, depth, width, height, done in
            if width == nil {
                fallback.fulfill()
                queue.asyncAfter(deadline: .now() + preparationDelay) { done(3840, 2400, 8) }
            } else {
                XCTAssertEqual(width, 2800); XCTAssertEqual(height, 1752)
                XCTAssertEqual(depth, 10)
                done(2800, 1750, depth)
                negotiated.fulfill()
            }
        }
        try await server.start(); defer { server.stop() }
        let peer = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.boundPort))!, using: .tcp)
        defer { peer.cancel() }
        var bytes = Data(); var answered = false
        func receive() {
            peer.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, complete, error in
                guard error == nil, !complete else { return }
                if let data { bytes.append(data) }
                if !answered, let range = bytes.range(of: Data([20,83,83,88,49])) {
                    let start = range.lowerBound
                    if bytes.count >= start + 7 {
                        let size = Int(bytes[start+5])*256 + Int(bytes[start+6])
                        if bytes.count >= start+7+size {
                            answered = true
                            var answer = StreamExtension.encode(["version":1,"kind":"capabilities","decodeWidth":2800,"decodeHeight":1752])!
                            answer.append(contentsOf:[15,0,0,10,240,0,0,6,216])
                            peer.send(content:answer.prefix(5),completion:.contentProcessed{_ in})
                            queue.asyncAfter(deadline:.now()+0.03) {
                                peer.send(content:answer.dropFirst(5),completion:.contentProcessed{_ in})
                            }
                        }
                    }
                }
                receive()
            }
        }
        peer.stateUpdateHandler = { state in
            if case .ready = state {
                receive()
                queue.asyncAfter(deadline:.now()+capabilitiesDelay) {
                    peer.send(content:Data([19,12,16,13,8]),completion:.contentProcessed{_ in})
                }
            }
        }
        peer.start(queue:queue)
        await fulfillment(of:[fallback,negotiated],timeout:5)
    }
}

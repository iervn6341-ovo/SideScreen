import XCTest
import Network
@testable import SideScreen

final class StreamExtensionIntegrationTests: XCTestCase {
    func testFragmentedCapabilitiesUnknownMessageAndLimitAppliedBeforeConfig() async throws {
        let server = StreamingServer(port: 0)
        server.targetFps = 120
        let prepared = expectation(description: "capability limits used before encoding")
        let identified = expectation(description: "stable device identity")
        let id = UUID().uuidString
        server.onDeviceIdentified = { value in XCTAssertEqual(value, id); identified.fulfill() }
        server.onStreamPreparationRequested = { codec, depth, width, height, done in
            XCTAssertEqual(width, 1600); XCTAssertEqual(height, 1000)
            prepared.fulfill(); done(1600, 1000, 8)
        }
        try await server.start()
        defer { server.stop() }
        let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.boundPort))!, using: .tcp)
        defer { client.cancel() }
        var buffer = Data()
        var replied = false
        func receive() {
            client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                XCTAssertNil(error)
                if let data { buffer.append(data) }
                if buffer.count >= 7 && buffer.first == 20 {
                    let length = Int(buffer[5]) * 256 + Int(buffer[6])
                    if buffer.count >= length + 7 && !replied {
                        replied = true
                        let hello = StreamExtension.decodeBody(Data(buffer.dropFirst(7).prefix(length)))
                        XCTAssertEqual(hello?["fps"] as? Int, 120)
                        var response = StreamExtension.encode(["version": 1, "kind": "future-message"])!
                        response.append(StreamExtension.encode(["version": 1, "kind": "capabilities",
                            "deviceID": id, "decodeWidth": 1600, "decodeHeight": 1000])!)
                        response.append(contentsOf: [15, 0, 0, 7, 128, 0, 0, 4, 176]) // renderer 1920x1200
                        client.send(content: response.prefix(5), completion: .contentProcessed { _ in })
                        client.send(content: response.dropFirst(5), completion: .contentProcessed { _ in })
                        return
                    }
                }
                receive()
            }
        }
        client.stateUpdateHandler = { state in
            if case .ready = state {
                client.send(content: Data([19, 13, 8]), completion: .contentProcessed { _ in })
                receive()
            }
        }
        client.start(queue: DispatchQueue(label: "extension.integration"))
        await fulfillment(of: [prepared, identified], timeout: 3)
    }
}

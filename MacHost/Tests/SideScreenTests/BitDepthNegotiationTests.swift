import XCTest
import Network
@testable import SideScreen

final class BitDepthNegotiationTests: XCTestCase {
    func testMain10OptInAndRuntimeDowngrade() async throws {
        let port=UInt16.random(in:30000...40000)
        let server=StreamingServer(port:port)
        let prepared=expectation(description:"both depths prepared"); prepared.expectedFulfillmentCount=2
        server.onStreamPreparationRequested = { _,depth,_,_,done in
            XCTAssertTrue(depth == 8 || depth == 10)
            prepared.fulfill(); done(1920,1200,depth)
        }
        try await server.start(); defer { server.stop() }
        let client=NWConnection(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:port)!,using:.tcp)
        defer { client.cancel() }
        let downgraded=expectation(description:"8-bit config after 10-bit config")
        var received=Data(); var selected=[Int](); var configs=0
        func read() {
            client.receive(minimumIncompleteLength:1,maximumLength:1024) { data,_,_,error in
                XCTAssertNil(error)
                if let data { received.append(data) }
                while !received.isEmpty {
                    if received[0] == 17 {
                        guard received.count>=2 else { break }
                        selected.append(Int(received[1])); received.removeFirst(2)
                    } else if received[0] == 1 {
                        guard received.count>=13 else { break }
                        received.removeFirst(13); configs+=1
                        if configs == 1 {
                            XCTAssertEqual(selected,[10])
                            let probe=NWConnection(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:port)!,using:.tcp)
                            probe.stateUpdateHandler = { state in
                                if case .ready = state {
                                    probe.receive(minimumIncompleteLength:1,maximumLength:13) { data,_,_,error in
                                        XCTAssertNil(error)
                                        XCTAssertEqual(data?.first,1)
                                        probe.cancel()
                                        client.send(content:Data([18]),completion:.contentProcessed { _ in })
                                    }
                                }
                            }
                            probe.start(queue:DispatchQueue(label:"passive-usb-probe"))
                        } else {
                            XCTAssertEqual(selected,[10,8]); downgraded.fulfill(); return
                        }
                    } else { XCTFail("unexpected server message"); return }
                    received=Data(received) // normalize Data's start index
                }
                if error == nil { read() }
            }
        }
        client.stateUpdateHandler = { state in
            if case .ready = state {
                client.send(content:Data([16,8]),completion:.contentProcessed { _ in }); read()
            }
        }
        DispatchQueue.global().asyncAfter(deadline:.now()+0.1) {
            client.start(queue:DispatchQueue(label:"bitdepth-test"))
        }
        wait(for:[prepared,downgraded],timeout:6)
    }

    func testEightBitPreferenceWinsOverMain10Client() async throws {
        UserDefaults.standard.set(true, forKey: StreamingServer.prefersEightBitKey)
        defer { UserDefaults.standard.removeObject(forKey: StreamingServer.prefersEightBitKey) }
        let server = StreamingServer(port: 0)
        let prepared = expectation(description: "prepared at 8-bit")
        server.onStreamPreparationRequested = { _, depth, _, _, done in
            XCTAssertEqual(depth, 8)
            prepared.fulfill(); done(1920, 1200, depth)
        }
        try await server.start(); defer { server.stop() }
        let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.boundPort))!, using: .tcp)
        defer { client.cancel() }
        client.stateUpdateHandler = { state in
            if case .ready = state { client.send(content: Data([16, 8]), completion: .contentProcessed { _ in }) }
        }
        client.start(queue: DispatchQueue(label: "eight-bit-preference"))
        await fulfillment(of: [prepared], timeout: 5)
    }
}

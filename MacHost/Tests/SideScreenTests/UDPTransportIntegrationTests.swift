import XCTest
import Network
@testable import SideScreen

final class UDPTransportIntegrationTests: XCTestCase {
    func testSessionTokenUDPAndLeaseFallback() async throws {
        let server = StreamingServer(port:0)
        server.expectedAuthToken = WirelessAuth.generateToken()
        server.onStreamPreparationRequested = { _,_,_,_,done in done(640,480,8) }
        let connected = expectation(description:"capability negotiation")
        let udpFrame = expectation(description:"UDP sync frame")
        let fallback = expectation(description:"TCP fallback after missing heartbeat")
        let badAck = expectation(description:"wrong session token must be rejected"); badAck.isInverted = true
        server.onClientConnected = { connected.fulfill() }
        server.onKeyframeRequested = { _ in server.sendFrame(Data(repeating:0x55,count:1400), timestamp:DispatchTime.now().uptimeNanoseconds,isKeyframe:true) }
        try await server.start(); defer { server.stop() }
        let queue = DispatchQueue(label:"udp.transport.integration")
        let tcp = NWConnection(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:try XCTUnwrap(server.boundPort))!,using:.tcp)
        defer { tcp.cancel() }
        var input = Data(); var datagrams:NWConnection?; var invalid:NWConnection?
        var gotUDP = false; var gotFallback = false
        defer { datagrams?.cancel(); invalid?.cancel() }
        func parse() {
            while let type = input.first {
                if type == 20 {
                    guard input.count >= 7 else { return }
                    let n = Int(input[input.startIndex+5])*256 + Int(input[input.startIndex+6])
                    guard input.count >= n+7 else { return }
                    let message = try! XCTUnwrap(StreamExtension.decodeBody(Data(input.dropFirst(7).prefix(n))))
                    input.removeFirst(n+7)
                    if message["kind"] as? String == "hello" {
                        let token = Data(base64Encoded:message["udpToken"] as! String)!
                        let port = NWEndpoint.Port(rawValue:UInt16(message["udpPort"] as! Int))!
                        var answer = StreamExtension.encode(["version":1,"kind":"capabilities","udpVideo":2])!
                        answer.append(contentsOf:[15,0,0,2,128,0,0,1,224])
                        tcp.send(content:answer,completion:.idempotent)
                        let bad = NWConnection(host:"127.0.0.1",port:port,using:.udp);invalid=bad
                        bad.stateUpdateHandler = { state in
                            if case .ready = state {
                                bad.send(content:Data("SSU2".utf8)+Data(repeating:0,count:32),completion:.idempotent)
                                bad.receiveMessage { data,_,_,_ in if data == Data("SSA2".utf8) {badAck.fulfill()} }
                            }
                        };bad.start(queue:queue)
                        let udp = NWConnection(host:"127.0.0.1",port:port,using:.udp);datagrams=udp
                        func receiveUDP() {
                            udp.receiveMessage { data,_,_,error in
                                guard error == nil else {return}
                                if let data, data.count > 10, data[8]&1 != 0, !gotUDP {
                                    gotUDP=true;udpFrame.fulfill()
                                }
                                receiveUDP()
                            }
                        }
                        udp.stateUpdateHandler = { state in
                            if case .ready = state {
                                receiveUDP()
                                queue.asyncAfter(deadline:.now()+0.2) {
                                    udp.send(content:Data("SSU2".utf8)+token,completion:.idempotent)
                                }
                            }
                        };udp.start(queue:queue)
                    } else if message["kind"] as? String == "transport", message["mode"] as? String == "tcp", !gotFallback {
                        gotFallback=true;fallback.fulfill()
                    }
                } else if type == 14 {
                    input.removeFirst()
                } else if type == 1 {
                    guard input.count>=13 else{return};input.removeFirst(13)
                } else if type == 11 || type == 17 || type == 10 {
                    guard input.count>=2 else{return};input.removeFirst(2)
                } else if type == 6 || type == 0 {
                    let header = type == 6 ? 14 : 5
                    guard input.count>=header else{return}
                    let n=input.dropFirst().prefix(4).reduce(0){($0<<8)|Int($1)}
                    guard input.count>=header+n else{return};input.removeFirst(header+n)
                } else { XCTFail("unexpected message \(type)");return }
            }
        }
        func receiveTCP() {
            tcp.receive(minimumIncompleteLength:1,maximumLength:16384) { data,_,done,error in
                guard !done,error==nil else{return}
                if let data {input.append(data);parse()};receiveTCP()
            }
        }
        tcp.stateUpdateHandler = { state in
            if case .ready = state {
                tcp.send(content:Data([19,13,8]),completion:.idempotent);receiveTCP()
            }
        }
        tcp.start(queue:queue)
        await fulfillment(of:[connected,udpFrame,fallback,badAck],timeout:5)
    }
}

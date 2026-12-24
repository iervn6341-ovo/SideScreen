import CryptoKit
import Foundation
import SRP
import Network
import XCTest
@testable import SideScreenPairing

final class CodePairingTests: XCTestCase {
    let token = Data(0..<32)
    func testRoundTripMutuallyAuthenticatesAndEncryptsTheGrant() throws {
        let pair = CodePairing.pairingID(token)
        let client = try CodePairingAttempt(code: "012345", port: 54321, pair: pair)
        let verifier = try CodeVerifier(code: "012345")
        let challenge = try verifier.challenge(client.hello, port: 54321, pair: pair)
        let answer = try client.answer(challenge.response)
        let proof = try challenge.verify(answer)
        let response = try challenge.grant(token: token, host: "192.168.1.10", port: 54321, name: "工作室 Mac", clientProof: proof)
        XCTAssertFalse(try CodePairing.encode(response).contains(token))
        let grant = try client.finish(response)
        XCTAssertEqual(grant.token, token); XCTAssertEqual(grant.port, 54321); XCTAssertEqual(grant.name, "工作室 Mac")
        XCTAssertEqual(grant.host, "192.168.1.10")
    }
    func testWrongCodeTamperingAndReplayedProofFail() throws {
        let pair = CodePairing.pairingID(token)
        let verifier = try CodeVerifier(code: "012345")
        let wrong = try CodePairingAttempt(code: "012346", port: 54321, pair: pair)
        let challenge = try verifier.challenge(wrong.hello, port: 54321, pair: pair)
        XCTAssertThrowsError(try challenge.verify(wrong.answer(challenge.response)))
        let client = try CodePairingAttempt(code: "012345", port: 54321, pair: pair)
        let first = try verifier.challenge(client.hello, port: 54321, pair: pair)
        let answer = try client.answer(first.response)
        let second = try verifier.challenge(client.hello, port: 54321, pair: pair)
        XCTAssertThrowsError(try second.verify(answer))
        var response = try first.grant(token: token, host: "192.168.1.10", port: 54321, name: "Mac", clientProof: first.verify(answer))
        response["proof"] = String(repeating: "00", count: 32)
        XCTAssertThrowsError(try client.finish(response))
        var bad = client.hello; bad["A"] = String(repeating: "00", count: 256)
        XCTAssertThrowsError(try verifier.challenge(bad, port: 54321, pair: pair))
        XCTAssertThrowsError(try verifier.challenge(client.hello, port: 54322, pair: pair))
    }
    func testGateExpiryOneUseAndRegenerationInvalidatePendingAttempts() throws {
        var time = 0.0
        let gate = PairingCodeGate(now: { time })
        XCTAssertThrowsError(try gate.reserve())
        gate.generate(code: "012345"); let old = try gate.reserve()
        gate.generate(code: "012345")
        XCTAssertThrowsError(try gate.consume(old))
        let ticket = try gate.reserve(); try gate.consume(ticket)
        XCTAssertNil(gate.code)
        XCTAssertThrowsError(try gate.consume(ticket)); XCTAssertThrowsError(try gate.reserve())
        gate.generate(code: "012345"); let expiring = try gate.reserve(); time = 120
        XCTAssertThrowsError(try gate.consume(expiring)); XCTAssertThrowsError(try gate.reserve())
    }
    func testGateLimitsConcurrentAndAbandonedAttempts() throws {
        let gate = PairingCodeGate(); gate.generate()
        let tickets = try (0..<5).map { _ in try gate.reserve() }
        XCTAssertEqual(gate.remaining, 0); XCTAssertThrowsError(try gate.reserve())
        try gate.consume(tickets.last!) // the fifth legitimate attempt is allowed to finish
        XCTAssertThrowsError(try gate.consume(tickets.first!))
    }
    func testIndependentPythonAndAndroidGoldenVector() throws {
        let url = Bundle.module.url(forResource: "pairing-vector", withExtension: "properties")!
        let lines = try String(contentsOf: url).split(separator: "\n").filter { !$0.hasPrefix("#") }
        let v = Dictionary(uniqueKeysWithValues: lines.map { line -> (String, String) in
            let parts = line.split(separator: "=", maxSplits: 1); return (String(parts[0]), String(parts[1]))
        })
        func bytes(_ key: String, _ size: Int) throws -> Data { try CodePairing.bytes(v[key], count: size) }
        let transcript = try CodePairing.transcript(port: 54321, pair: v["pair"]!, salt: bytes("salt", 32),
            a: bytes("A", 256), b: bytes("B", 256), cn: bytes("clientNonce", 16), sn: bytes("serverNonce", 16))
        XCTAssertEqual(CodePairing.hex(transcript), v["transcript"])
        let key = CodePairing.key(SRPKey(try bytes("secret", 256)), transcript: transcript)
        XCTAssertEqual(key.withUnsafeBytes { CodePairing.hex(Data($0)) }, v["key"])
        XCTAssertEqual(CodePairing.hex(CodePairing.proof(key, "client", transcript)), v["proof"])
        let box = try AES.GCM.SealedBox(combined: Data(base64Encoded: v["box"]!)!)
        let grant = try CodePairing.decode(AES.GCM.open(box, using: key, authenticating: transcript))
        XCTAssertEqual(grant["token"], v["token"])
        XCTAssertEqual(grant["host"], "192.168.1.10")
    }
    func testCodeValidationRejectsNonASCIIAndWrongLengths() {
        XCTAssertTrue(CodePairing.validCode("000001"))
        for code in ["12345", "1234567", "１２３４５６", "123 45", "abcdef"] { XCTAssertFalse(CodePairing.validCode(code)) }
    }
    func testCancellationClosesABlockedPairingExchange() async throws {
        let queue = DispatchQueue(label: "pairing-cancellation-test")
        let listener = try NWListener(using: .tcp, on: .any)
        var peers: [NWConnection] = []
        defer { listener.cancel(); queue.sync { peers.forEach { $0.cancel() } } }
        let received = expectation(description: "client sent its public hello")
        listener.newConnectionHandler = { connection in
            peers.append(connection); connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if data?.isEmpty == false { received.fulfill() }
                // Intentionally do not send a challenge.
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: listener.stateUpdateHandler = nil; continuation.resume()
                case .failed(let error): listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        let task = Task {
            try await CodePairingClient.pair(host: "127.0.0.1", pairingPort: listener.port!.rawValue,
                streamPort: 54321, pair: CodePairing.pairingID(token), code: "012345")
        }
        await fulfillment(of: [received], timeout: 3)
        let start = Date(); task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled pairing must not return credentials") }
        catch { XCTAssertEqual(error as? CodePairingError, .cancelled) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}

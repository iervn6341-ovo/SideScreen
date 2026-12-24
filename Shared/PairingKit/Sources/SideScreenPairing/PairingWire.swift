import Foundation
import Network

public enum PairingWire {
    public static func send(_ value: [String: String], on connection: NWConnection,
                            completion: @escaping (Error?) -> Void) {
        do {
            let body = try CodePairing.encode(value)
            guard body.count <= 4096 else { throw CodePairingError.invalidMessage }
            var size = UInt32(body.count).bigEndian
            let frame = withUnsafeBytes(of: &size) { Data($0) } + body
            connection.send(content: frame, completion: .contentProcessed(completion))
        } catch { completion(error) }
    }
    public static func receive(on connection: NWConnection, completion: @escaping (Result<[String: String], Error>) -> Void) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { data, _, _, error in
            guard error == nil, let data, data.count == 4 else { completion(.failure(error ?? CodePairingError.network)); return }
            let size = data.reduce(0) { $0 << 8 | Int($1) }
            guard (1...4096).contains(size) else { completion(.failure(CodePairingError.invalidMessage)); return }
            connection.receive(minimumIncompleteLength: size, maximumLength: size) { data, _, _, error in
                guard error == nil, let data, data.count == size else { completion(.failure(error ?? CodePairingError.network)); return }
                completion(Result { try CodePairing.decode(data) })
            }
        }
    }
}

public enum CodePairingClient {
    public static func pair(host: String, pairingPort: UInt16, streamPort: UInt16,
                            pair: String, code: String) async throws -> CodePairingGrant {
        let session = ClientSession(host: host, pairingPort: pairingPort, streamPort: streamPort, pair: pair, code: code)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in session.start { continuation.resume(with: $0) } }
        } onCancel: { session.cancel() }
    }
}

private final class ClientSession: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.sidescreen.code-pairing.client", qos: .userInitiated)
    let connection: NWConnection
    let port: UInt16
    let pair: String
    let code: String
    var completion: ((Result<CodePairingGrant, Error>) -> Void)?
    var done = false
    var timeout: DispatchWorkItem?
    init(host: String, pairingPort: UInt16, streamPort: UInt16, pair: String, code: String) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: pairingPort)!, using: .tcp)
        self.port = streamPort; self.pair = pair; self.code = code
    }
    func cancel() { queue.async { self.finish(.failure(CodePairingError.cancelled)) } }
    func start(_ completion: @escaping (Result<CodePairingGrant, Error>) -> Void) {
        queue.async {
            guard !self.done else { completion(.failure(CodePairingError.cancelled)); return }
            self.completion = completion
            do {
                let attempt = try CodePairingAttempt(code: self.code, port: self.port, pair: self.pair)
                let timeout = DispatchWorkItem { [weak self] in self?.finish(.failure(CodePairingError.network)) }
                self.timeout = timeout; self.queue.asyncAfter(deadline: .now() + 10, execute: timeout)
                self.connection.stateUpdateHandler = { [weak self] state in
                    guard let self, !self.done else { return }
                    switch state {
                    case .ready:
                        self.connection.stateUpdateHandler = nil
                        PairingWire.send(attempt.hello, on: self.connection) { error in
                            if let error { self.finish(.failure(error)); return }
                            PairingWire.receive(on: self.connection) { challenge in
                                do {
                                    let answer = try attempt.answer(challenge.get())
                                    PairingWire.send(answer, on: self.connection) { error in
                                        if let error { self.finish(.failure(error)); return }
                                        PairingWire.receive(on: self.connection) { response in
                                            self.finish(Result { try attempt.finish(response.get()) })
                                        }
                                    }
                                } catch { self.finish(.failure(error)) }
                            }
                        }
                    case .failed: self.finish(.failure(CodePairingError.network))
                    default: break
                    }
                }
                self.connection.start(queue: self.queue)
            } catch { self.finish(.failure(error)) }
        }
    }
    func finish(_ result: Result<CodePairingGrant, Error>) {
        guard !done else { return }; done = true
        timeout?.cancel(); timeout = nil
        connection.stateUpdateHandler = nil; connection.cancel()
        let callback = completion; completion = nil; callback?(result)
    }
}

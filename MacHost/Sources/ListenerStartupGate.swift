import Foundation
import Network

enum StreamingServerStartError: LocalizedError {
    case listenerFailed(port: UInt16, underlying: Error)
    case cancelledBeforeReady(port: UInt16)
    case startupTimedOut(port: UInt16, lastWaitingError: Error?)

    var errorDescription: String? {
        switch self {
        case .listenerFailed(let port, let underlying):
            return "Could not listen on port \(port): \(underlying.localizedDescription)"
        case .cancelledBeforeReady(let port):
            return "Server startup on port \(port) was cancelled before the listener became ready."
        case .startupTimedOut(let port, let lastWaitingError):
            let detail = lastWaitingError.map { " Last listener error: \($0.localizedDescription)" } ?? ""
            return "Timed out while waiting for the server to listen on port \(port).\(detail)"
        }
    }
}

/// Bridges NWListener's state callback to async startup without risking a
/// leaked or double-resumed continuation. The listener may publish a state
/// before `wait()` installs its continuation, so the first result is cached.
final class ListenerStartupGate: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Void, Error>)
        case completed(Result<Void, Error>)
    }

    private let lock = NSLock()
    private var state: State = .pending
    private var lastWaitingError: Error?

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completedResult: Result<Void, Error>?
                lock.lock()
                switch state {
                case .pending:
                    state = .waiting(continuation)
                    completedResult = nil
                case .completed(let result):
                    completedResult = result
                case .waiting:
                    // A StreamingServer has exactly one startup waiter.
                    completedResult = .failure(
                        NSError(
                            domain: "StreamingServer",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Server startup was awaited more than once."]
                        )
                    )
                }
                lock.unlock()

                if let completedResult {
                    continuation.resume(with: completedResult)
                }
            }
        } onCancel: {
            resolve(.failure(CancellationError()))
        }
    }

    func noteWaitingError(_ error: Error) {
        lock.lock()
        lastWaitingError = error
        lock.unlock()
    }

    func resolveTimeout(port: UInt16) {
        lock.lock()
        let waitingError = lastWaitingError
        lock.unlock()
        resolve(.failure(StreamingServerStartError.startupTimedOut(port: port, lastWaitingError: waitingError)))
    }

    func resolve(_ result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>?
        lock.lock()
        switch state {
        case .pending:
            state = .completed(result)
            continuation = nil
        case .waiting(let waiter):
            state = .completed(result)
            continuation = waiter
        case .completed:
            continuation = nil
        }
        lock.unlock()

        continuation?.resume(with: result)
    }
}


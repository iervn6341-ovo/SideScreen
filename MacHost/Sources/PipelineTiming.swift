import Foundation
import os

/// Bounded, per-stream diagnostics. Aggregates on the calling thread; the existing
/// debug logger writes asynchronously. Never holds this lock across VT/network calls.
final class PipelineTiming {
    struct Metric {
        var count = 0
        var sum: UInt64 = 0
        var max: UInt64 = 0
        mutating func add(_ value: UInt64) {
            count += 1; sum &+= value; max = Swift.max(max, value)
        }
    }
    struct State {
        var start: UInt64 = 0
        var metrics: [String: Metric] = [:]
        var submissions: [UInt64: UInt64] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let label: String
    init(label: String) { self.label = label }

    func record(_ name: String, value: UInt64 = 1) {
        let now = DispatchTime.now().uptimeNanoseconds
        let report: [String: Metric]? = state.withLock { s in
            if s.start == 0 { s.start = now }
            s.metrics[name, default: Metric()].add(value)
            // `now` is read before the lock: a concurrent caller may already
            // have moved `start` past it (encoder callback vs capture drain).
            // Unsigned subtraction would trap there (crash 2026-10-30).
            guard now > s.start, now - s.start >= 1_000_000_000 else { return nil }
            let result = s.metrics
            s.metrics.removeAll(keepingCapacity: true)
            s.start = now
            return result
        }
        guard let report else { return }
        let fields = report.keys.sorted().map { key -> String in
            let m = report[key]!
            if key.hasSuffix("Ns") {
                return "\(key.dropLast(2))Ms(avg/max)=\(String(format: "%.3f/%.3f", Double(m.sum) / Double(m.count) / 1e6, Double(m.max) / 1e6)),n=\(m.count)"
            }
            return "\(key)(sum/max)=\(m.sum)/\(m.max),n=\(m.count)"
        }.joined(separator: " ")
        debugLog("Timing[\(label)]: \(fields)")
    }

    func submitted(token: UInt64, now: UInt64) {
        state.withLock { s in
            // Missing callbacks must not cause unbounded diagnostics memory.
            if s.submissions.count >= 64, let oldest = s.submissions.keys.min() {
                s.submissions.removeValue(forKey: oldest)
            }
            s.submissions[token] = now
        }
    }
    @discardableResult
    func removeSubmission(token: UInt64) -> UInt64? {
        state.withLock { $0.submissions.removeValue(forKey: token) }
    }
    func completed(token: UInt64, now: UInt64) {
        if let start = removeSubmission(token: token), now >= start {
            record("vtCallbackNs", value: now - start)
        }
    }
}

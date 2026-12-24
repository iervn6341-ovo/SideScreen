import XCTest
@testable import SideScreen

final class PipelineTimingTests: XCTestCase {
    func testOutOfOrderCallbacksKeepOwnSubmissionTimes() {
        let timing = PipelineTiming(label: "test")
        timing.submitted(token: 10, now: 100)
        timing.submitted(token: 20, now: 200)
        XCTAssertEqual(timing.removeSubmission(token: 20), 200)
        XCTAssertEqual(timing.removeSubmission(token: 10), 100)
        XCTAssertNil(timing.removeSubmission(token: 20))
    }
    func testMissingCallbacksAreBoundedAndEvictOldest() {
        let timing = PipelineTiming(label: "test")
        for n in UInt64(1)...100 { timing.submitted(token: n, now: n * 10) }
        XCTAssertNil(timing.removeSubmission(token: 36))
        XCTAssertEqual(timing.removeSubmission(token: 37), 370)
        XCTAssertEqual(timing.removeSubmission(token: 100), 1000)
    }
    func testMetricPreservesCountTotalAndPeak() {
        var metric = PipelineTiming.Metric()
        for n: UInt64 in [3, 12, 6] { metric.add(n) }
        XCTAssertEqual(metric.count, 3)
        XCTAssertEqual(metric.sum, 21)
        XCTAssertEqual(metric.max, 12)
    }
}

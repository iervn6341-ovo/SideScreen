import XCTest
import CoreVideo
@testable import SideScreen

final class ProcessedFrameCacheTests: XCTestCase {
    private func buffer() throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &result), kCVReturnSuccess)
        return try XCTUnwrap(result)
    }

    func testRepeatedContentRunsProcessingOnceButStillReturnsFrame() throws {
        let cache = ProcessedFrameCache()
        let source = try buffer(), output = try buffer(), revision = UUID()
        var calls = 0
        for _ in 0..<30 {
            let result = cache.process(source, revision: revision, amount: 0.5) { _ in
                calls += 1
                return output
            }
            XCTAssertTrue(result === output)
        }
        XCTAssertEqual(calls, 1)
    }

    func testReusedSurfaceWithNewContentAndSettingChangeAreNotCached() throws {
        let cache = ProcessedFrameCache(), source = try buffer()
        var calls = 0
        let transform: (CVPixelBuffer) -> CVPixelBuffer? = { source in calls += 1; return source }
        let first = UUID(), second = UUID()
        _ = cache.process(source, revision: first, amount: 0.5, transform: transform)
        _ = cache.process(source, revision: second, amount: 0.5, transform: transform)
        _ = cache.process(source, revision: second, amount: 0, transform: transform)
        XCTAssertEqual(calls, 3)
        _ = cache.process(source, revision: second, amount: 0, transform: transform)
        XCTAssertEqual(calls, 3)
        cache.clear()
        _ = cache.process(source, revision: second, amount: 0, transform: transform)
        XCTAssertEqual(calls, 4)
    }

    func testUnknownRevisionNeverReusesAndFailureDoesNotReturnStalePixels() throws {
        let cache = ProcessedFrameCache(), source = try buffer(), revision = UUID()
        var calls = 0
        for _ in 0..<2 {
            _ = cache.process(source, revision: nil, amount: 0) { source in calls += 1; return source }
        }
        XCTAssertEqual(calls, 2)
        _ = cache.process(source, revision: revision, amount: 0) { $0 }
        XCTAssertNil(cache.process(source, revision: UUID(), amount: 0) { _ in nil })
        XCTAssertNil(cache.process(source, revision: revision, amount: 0) { _ in nil })
    }
}

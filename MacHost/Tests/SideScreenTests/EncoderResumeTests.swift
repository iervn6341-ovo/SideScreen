import XCTest
import CoreVideo
import CoreMedia
@testable import SideScreen

final class EncoderResumeTests: XCTestCase {
    func testHardwareEncoderProducesFreshFrameImmediatelyAfterWarmIdle() throws {
        let encoder = VideoEncoder(width: 320, height: 240, bitrateMbps: 20,
                                   quality: "medium", frameRate: 120, diagnosticLabel: "resume-test")
        XCTAssertTrue(encoder.isReady, "This test requires hardware encoder access")
        guard encoder.isReady else { return }
        encoder.shadowLiftAmount = 0
        var raw: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, StreamColorPolicy.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &raw), kCVReturnSuccess)
        let buffer = try XCTUnwrap(raw)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), 32,
               CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0))
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128,
               CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let output = DispatchSemaphore(value: 0)
        encoder.onEncodedFrame = { _,_,_ in output.signal() }
        let revision = UUID()
        func submit(_ revision: UUID, keepalive: Bool) {
            encoder.encode(pixelBuffer: buffer,
                           presentationTimeStamp: CMTime(value: Int64(DispatchTime.now().uptimeNanoseconds / 1000), timescale: 1_000_000),
                           contentRevision: revision, isKeepalive: keepalive)
        }
        submit(revision, keepalive: false)
        guard output.wait(timeout: .now() + 2) == .success else { XCTFail("Initial frame produced no output"); return }
        // Preserve a warm session for longer than the active-hold duration.
        for _ in 0..<50 {
            Thread.sleep(forTimeInterval: 1.0 / 30)
            submit(revision, keepalive: true)
            guard output.wait(timeout: .now() + 1) == .success else { XCTFail("Warm frame produced no output"); return }
        }
        // No timer tick or cooldown is needed to submit genuinely new content.
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), 160, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let generation = encoder.sessionGeneration
        encoder.updateSettings(bitrateMbps: 30, quality: "medium", gamingBoost: false)
        XCTAssertEqual(encoder.sessionGeneration, generation, "A bitrate-only update must keep the warm session")
        XCTAssertTrue(encoder.updateAutomaticBitrate(15))
        XCTAssertEqual(encoder.sessionGeneration, generation)
        let start = DispatchTime.now().uptimeNanoseconds
        submit(UUID(), keepalive: false)
        XCTAssertEqual(output.wait(timeout: .now() + 1), .success)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        XCTAssertLessThan(elapsed, 100, "Small warm frame must not wait for a cooldown or session restart")
        print("RESUME_TEST fresh submit-to-output=\(elapsed)ms (320x240; not a Mission Control benchmark)")
    }
}

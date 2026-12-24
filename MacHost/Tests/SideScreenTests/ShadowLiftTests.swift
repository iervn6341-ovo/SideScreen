import XCTest
import CoreVideo
import Metal
@testable import SideScreen

final class ShadowLiftTests: XCTestCase {
    func testCurvePreservesEndpointsHighlightsAndOrdering() {
        XCTAssertEqual(ShadowLift.lookupTable(amount: 0), Array(0...255).map(UInt8.init))
        for amount in [0.2, 0.5, 1.0] {
            let lut = ShadowLift.lookupTable(amount: amount)
            XCTAssertEqual(Array(lut[0...16]), Array(0...16).map(UInt8.init))
            XCTAssertEqual(Array(lut[96...255]), Array(96...255).map(UInt8.init))
            XCTAssertGreaterThan(lut[32], 32)
            XCTAssertGreaterThan(lut[64], 64)
            for index in 1..<256 { XCTAssertGreaterThanOrEqual(lut[index], lut[index - 1]) }
        }
        XCTAssertEqual(ShadowLift.lookupTable(amount: .nan), ShadowLift.lookupTable(amount: 0))
    }

    func testRealBufferDoesNotMutateSourceOrChromaAndDoesNotAccumulate() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 256, 64,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        let source = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(source, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(source, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        for row in 0..<64 {
            for col in 0..<256 { y[row * stride + col] = UInt8(col) }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(source, 1)!, 137,
            CVPixelBufferGetBytesPerRowOfPlane(source, 1) * 32)
        CVPixelBufferUnlockBaseAddress(source, [])
        StreamColorPolicy.labelCapturedBuffer(source)
        let processor = ShadowLift()
        XCTAssertTrue(processor.process(source, amount: 0) === source)
        let first = processor.process(source, amount: 0.5)
        let second = processor.process(source, amount: 0.5)
        XCTAssertFalse(first === source)
        XCTAssertTrue(processor.process(source, amount: 0) === source)
        for result in [first, second] {
            CVPixelBufferLockBaseAddress(result, .readOnly)
            let values = CVPixelBufferGetBaseAddressOfPlane(result, 0)!.assumingMemoryBound(to: UInt8.self)
            let uv = CVPixelBufferGetBaseAddressOfPlane(result, 1)!.assumingMemoryBound(to: UInt8.self)
            XCTAssertEqual(values[16], 16)
            XCTAssertGreaterThan(values[32], 32)
            XCTAssertEqual(values[235], 235)
            for row in 0..<32 {
                for col in 0..<256 { XCTAssertEqual(uv[row * CVPixelBufferGetBytesPerRowOfPlane(result, 1) + col], 137) }
            }
            CVPixelBufferUnlockBaseAddress(result, .readOnly)
            XCTAssertEqual(CVBufferCopyAttachment(result, kCVImageBufferTransferFunctionKey, nil) as? String,
                           kCVImageBufferTransferFunction_sRGB as String)
        }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        XCTAssertEqual(y[32], 32)
        CVPixelBufferUnlockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(first, .readOnly)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(first, .readOnly)
            CVPixelBufferUnlockBaseAddress(second, .readOnly)
        }
        XCTAssertEqual(memcmp(CVPixelBufferGetBaseAddressOfPlane(first, 0)!,
                              CVPixelBufferGetBaseAddressOfPlane(second, 0)!, 256), 0)
    }
}

extension ShadowLiftTests {
    private func fixture(_ sample: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &buffer), kCVReturnSuccess)
        let b = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let ptr = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<64 { for x in 0..<64 { ptr[y * CVPixelBufferGetBytesPerRowOfPlane(b, 0) + x] = sample(x, y) } }
        memset(CVPixelBufferGetBaseAddressOfPlane(b, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * 32)
        return b
    }

    private func luma(_ b: CVPixelBuffer, _ x: Int, _ y: Int) -> Int {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        return Int(CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)[y * CVPixelBufferGetBytesPerRowOfPlane(b, 0) + x])
    }

    func testRestorationReducesNoiseAndWeakBlockEdgesWithoutBlurringStrongEdges() throws {
        XCTAssertNotNil(ShadowRestorationMetal(), "Metal pipeline must compile on this Mac")
        for gpu in [false, true] {
            let processor = ShadowLift(useMetal: gpu)
            let lut = ShadowLift.lookupTable(amount: 1)
            let noise = try fixture { x, y in (x+y)%2 == 0 ? 38 : 42 }
            let cleaned = processor.process(noise, amount: 1)
            XCTAssertLessThan(abs(luma(cleaned, 20, 20)-luma(cleaned, 21, 20)), Int(lut[42])-Int(lut[38]))
            let blocks = try fixture { x, _ in x < 32 ? 32 : 38 }
            let deblocked = processor.process(blocks, amount: 1)
            XCTAssertLessThan(luma(deblocked, 32, 20)-luma(deblocked, 31, 20), Int(lut[38])-Int(lut[32]))
            let edge = try fixture { x, _ in x < 32 ? 32 : 180 }
            let preserved = processor.process(edge, amount: 1)
            XCTAssertEqual(luma(preserved, 31, 20), Int(lut[32]), accuracy: 1)
            XCTAssertEqual(luma(preserved, 32, 20), 180)
            let line = try fixture { x, _ in x == 32 ? 56 : 32 }
            XCTAssertEqual(luma(processor.process(line, amount: 1), 32, 20), Int(lut[56]), accuracy: 1)
            let black = try fixture { _, _ in 16 }
            XCTAssertEqual(luma(processor.process(black, amount: 1), 20, 20), 16)
        }
    }

    func testLegacyCPUAndGPUAgreeForFlatLumaAndChromaNoiseIsReduced() throws {
        let source = try fixture { _, _ in 40 }
        CVPixelBufferLockBaseAddress(source, [])
        let uv = CVPixelBufferGetBaseAddressOfPlane(source, 1)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        for y in 0..<32 { for x in 0..<32 {
            uv[y*stride+x*2] = (x+y)%2 == 0 ? 126 : 130
            uv[y*stride+x*2+1] = 128
        } }
        CVPixelBufferUnlockBaseAddress(source, [])
        let renderer = try XCTUnwrap(ShadowRestorationMetal())
        let directOutput = try fixture { _, _ in 0 }
        XCTAssertTrue(renderer.process(source, into: directOutput, amount: 0.6), "GPU dispatch must succeed, not silently fall back")
        let cpu = ShadowLift(useMetal: false).process(source, amount: 0.6)
        let gpu = ShadowLift().process(source, amount: 0.6)
        CVPixelBufferLockBaseAddress(cpu, .readOnly)
        CVPixelBufferLockBaseAddress(gpu, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(cpu, .readOnly); CVPixelBufferUnlockBaseAddress(gpu, .readOnly) }
        for plane in 0..<2 {
            let a = CVPixelBufferGetBaseAddressOfPlane(cpu, plane)!.assumingMemoryBound(to: UInt8.self)
            let b = CVPixelBufferGetBaseAddressOfPlane(gpu, plane)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<CVPixelBufferGetHeightOfPlane(cpu, plane) { for x in 0..<64 {
                XCTAssertLessThanOrEqual(abs(Int(a[y*CVPixelBufferGetBytesPerRowOfPlane(cpu, plane)+x])-Int(b[y*CVPixelBufferGetBytesPerRowOfPlane(gpu, plane)+x])),1)
            } }
        }
        let filtered = CVPixelBufferGetBaseAddressOfPlane(gpu, 1)!.assumingMemoryBound(to: UInt8.self)
        let row = 16 * CVPixelBufferGetBytesPerRowOfPlane(gpu, 1)
        XCTAssertLessThan(abs(Int(filtered[row+32])-Int(filtered[row+34])), 4)
    }
}


extension ShadowLiftTests {
    func testBrightPixelsKeepLumaAndSharedChromaAtDarkBoundaries() throws {
        // Each UV group has three dark pixels and one bright pixel at the
        // bottom-right, so a top-left-only guide would incorrectly filter UV.
        let source = try fixture { x, y in
            x % 2 == 1 && y % 2 == 1 ? UInt8(96 + ((x + y) % 140)) : 32
        }
        CVPixelBufferLockBaseAddress(source, [])
        let sourceUV = CVPixelBufferGetBaseAddressOfPlane(source, 1)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        for y in 0..<32 { for x in 0..<64 { sourceUV[y*stride+x] = (x/2+y)%2 == 0 ? 126 : 130 } }
        CVPixelBufferUnlockBaseAddress(source, [])
        for gpu in [false, true] {
            for amount in [0.3, 1.0] {
                let result = ShadowLift(useMetal: gpu).process(source, amount: amount)
                for y in Swift.stride(from: 1, to: 64, by: 2) {
                    for x in Swift.stride(from: 1, to: 64, by: 2) {
                        XCTAssertEqual(luma(result, x, y), luma(source, x, y))
                    }
                }
                CVPixelBufferLockBaseAddress(source, .readOnly)
                CVPixelBufferLockBaseAddress(result, .readOnly)
                for row in 0..<32 {
                    XCTAssertEqual(memcmp(CVPixelBufferGetBaseAddressOfPlane(source, 1)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(source, 1)),
                                          CVPixelBufferGetBaseAddressOfPlane(result, 1)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(result, 1)), 64), 0)
                }
                CVPixelBufferUnlockBaseAddress(result, .readOnly)
                CVPixelBufferUnlockBaseAddress(source, .readOnly)
            }
        }
    }
}


extension ShadowLiftTests {
    func testGuidedRestorationReducesBroadWeakStepsAndPreservesThinLines() throws {
        let filter = ShadowLift()
        let lut = ShadowLift.lookupTable(amount: 1)
        let broad = try fixture { x, _ in x < 32 ? 30 : 32 }
        let result = filter.process(broad, amount: 1)
        XCTAssertLessThan(luma(result, 32, 32)-luma(result, 31, 32), Int(lut[32])-Int(lut[30]))
        for background: UInt8 in [24, 40, 70] {
            let line = try fixture { x, _ in x == 32 ? background+16 : background }
            let output = filter.process(line, amount: 1)
            XCTAssertEqual(luma(output,32,32),Int(lut[Int(background)+16]),accuracy:1)
        }
        let edge = try fixture { x, _ in x < 32 ? 32 : 180 }
        let output = filter.process(edge, amount: 1)
        for x in 0..<32 { XCTAssertEqual(luma(output,x,32),Int(lut[32]),accuracy:1) }
        for x in 32..<64 { XCTAssertEqual(luma(output,x,32),180) }
    }
}


extension ShadowLiftTests {
    func testFaintShadowLineKeepsContrastRatherThanBeingFlattened() throws {
        let source = try fixture { x, _ in x == 32 ? 32 : 30 }
        let old = try fixture { _, _ in 0 }
        XCTAssertTrue(try XCTUnwrap(LegacyShadowRestorationMetal()).process(source,into:old,amount:1))
        let new = ShadowLift().process(source,amount:1)
        let oldContrast = luma(old,32,32)-luma(old,28,32)
        let newContrast = luma(new,32,32)-luma(new,28,32)
        XCTAssertGreaterThan(oldContrast,0)
        XCTAssertGreaterThanOrEqual(Double(newContrast),Double(oldContrast)*0.6)
    }
}

extension ShadowLiftTests {
    /// The renderer keeps textures per size and bit depth; a depth change at
    /// the same size must not reuse the 8-bit guide.
    func testSwitchingBitDepthMatchesAFreshRenderer() throws {
        func buffer(_ format: OSType, _ fill: (UnsafeMutableRawPointer, Int, Int) -> Void) throws -> CVPixelBuffer {
            var made: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, format,
                [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made), kCVReturnSuccess)
            let result = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(result, [])
            for plane in 0..<2 {
                fill(CVPixelBufferGetBaseAddressOfPlane(result, plane)!, CVPixelBufferGetBytesPerRowOfPlane(result, plane),
                     CVPixelBufferGetHeightOfPlane(result, plane))
            }
            CVPixelBufferUnlockBaseAddress(result, [])
            return result
        }
        let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let eight = try buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { memset($0, 40, $1 * $2) }
        let ten = try buffer(tenBit) { base, stride, rows in
            for y in 0..<rows { for x in 0..<64 {
                (base + y * stride).assumingMemoryBound(to: UInt16.self)[x] = UInt16(160 + (x * 7 + y * 3) % 9) << 6
            } }
        }
        let eightOut = try buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { memset($0, 0, $1 * $2) }
        let reusedOut = try buffer(tenBit) { memset($0, 0, $1 * $2) }
        let freshOut = try buffer(tenBit) { memset($0, 0, $1 * $2) }
        let reused = try XCTUnwrap(ShadowRestorationMetal()), fresh = try XCTUnwrap(ShadowRestorationMetal())
        XCTAssertTrue(reused.process(eight, into: eightOut, amount: 1))
        XCTAssertTrue(reused.process(ten, into: reusedOut, amount: 1))
        XCTAssertTrue(fresh.process(ten, into: freshOut, amount: 1))
        for output in [reusedOut, freshOut] { CVPixelBufferLockBaseAddress(output, .readOnly) }
        defer { for output in [reusedOut, freshOut] { CVPixelBufferUnlockBaseAddress(output, .readOnly) } }
        for plane in 0..<2 {
            let a = CVPixelBufferGetBaseAddressOfPlane(reusedOut, plane)!, b = CVPixelBufferGetBaseAddressOfPlane(freshOut, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(reusedOut, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(reusedOut, plane) {
                XCTAssertEqual(memcmp(a + y * stride, b + y * stride, 128), 0)
            }
        }
    }
}

extension ShadowLiftTests {
    func testRaisedQueueStillRunsAndIsRaisedOnlyOnce() throws {
        let queue = try XCTUnwrap(MTLCreateSystemDefaultDevice()?.makeCommandQueue())
        if MetalQueuePriority.raise(queue) { XCTAssertFalse(MetalQueuePriority.raise(queue)) }
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
    }
}

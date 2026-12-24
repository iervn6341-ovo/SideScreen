import XCTest
import ScreenCaptureKit
import VideoToolbox
@testable import SideScreen

final class StreamColorPolicyTests: XCTestCase {
    func testCaptureRequestsConversionInsteadOfRelabellingPixels() {
        let config = SCStreamConfiguration()
        StreamColorPolicy.configureCapture(config)
        XCTAssertEqual(config.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(config.colorSpaceName, CGColorSpace.sRGB)
        XCTAssertEqual(config.colorMatrix, CGDisplayStream.yCbCrMatrix_ITU_R_709_2)
        let fallback = StreamColorPolicy.fallbackProperties as NSDictionary
        let colorSpace = fallback[CGDisplayStream.colorSpace] as! CGColorSpace
        XCTAssertEqual(colorSpace.name, CGColorSpace.sRGB)
        XCTAssertEqual(fallback[CGDisplayStream.yCbCrMatrix] as? String,
                       CGDisplayStream.yCbCrMatrix_ITU_R_709_2 as String)
    }

    func testAVCGrayscaleRoundTrip() throws { try roundTrip(codec: kCMVideoCodecType_H264) }
    func testHEVCGrayscaleRoundTrip() throws { try roundTrip(codec: kCMVideoCodecType_HEVC) }

    private final class Output {
        var sample: CMSampleBuffer?
        var image: CVPixelBuffer?
        var status: OSStatus = noErr
    }

    /// Exercise the actual platform codecs: near-black/white steps must survive
    /// as video-range values, and compressed frames must carry BT.709 metadata.
    private func roundTrip(codec: CMVideoCodecType) throws {
        let output = Output()
        let context = Unmanaged.passUnretained(output).toOpaque()
        var encoder: VTCompressionSession?
        let created = VTCompressionSessionCreate(
            allocator: nil, width: 256, height: 64, codecType: codec,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { context, _, status, _, sample in
                let output = Unmanaged<Output>.fromOpaque(context!).takeUnretainedValue()
                output.status = status
                output.sample = sample
            }, refcon: context, compressionSessionOut: &encoder)
        XCTAssertEqual(created, noErr)
        let session = try XCTUnwrap(encoder)
        defer { VTCompressionSessionInvalidate(session) }
        StreamColorPolicy.configureEncoder(session)
        XCTAssertEqual(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality,
                                           value: 1.0 as CFNumber), noErr)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 256, 64, StreamColorPolicy.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        let source = try XCTUnwrap(buffer)
        let levels: [UInt8] = [16, 24, 40, 80, 128, 200, 227, 235]
        CVPixelBufferLockBaseAddress(source, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(source, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        for row in 0..<64 {
            for column in 0..<256 { y[row * stride + column] = levels[column / 32] }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(source, 1)!, 128,
               CVPixelBufferGetBytesPerRowOfPlane(source, 1) * 32)
        CVPixelBufferUnlockBaseAddress(source, [])
        XCTAssertEqual(VTCompressionSessionEncodeFrame(session, imageBuffer: source,
            presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 60),
            frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil), noErr)
        XCTAssertEqual(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), noErr)
        XCTAssertEqual(output.status, noErr)
        let sample = try XCTUnwrap(output.sample)
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        for key in [kCMFormatDescriptionExtension_ColorPrimaries,
                    kCMFormatDescriptionExtension_TransferFunction,
                    kCMFormatDescriptionExtension_YCbCrMatrix] {
            XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: key) as? String,
                           (key == kCMFormatDescriptionExtension_TransferFunction
                            ? kCVImageBufferTransferFunction_sRGB
                            : kCVImageBufferColorPrimaries_ITU_R_709_2) as String)
        }
        let fullRange = CMFormatDescriptionGetExtension(format,
            extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool
        XCTAssertNotEqual(fullRange, true)

        var decoder: VTDecompressionSession?
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { context, _, status, _, image, _, _ in
                let output = Unmanaged<Output>.fromOpaque(context!).takeUnretainedValue()
                output.status = status
                output.image = image
            }, decompressionOutputRefCon: context)
        XCTAssertEqual(VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: StreamColorPolicy.pixelFormat] as CFDictionary,
            outputCallback: &callback, decompressionSessionOut: &decoder), noErr)
        let decodeSession = try XCTUnwrap(decoder)
        defer { VTDecompressionSessionInvalidate(decodeSession) }
        XCTAssertEqual(VTDecompressionSessionDecodeFrame(decodeSession, sampleBuffer: sample,
            flags: [], frameRefcon: nil, infoFlagsOut: nil), noErr)
        XCTAssertEqual(VTDecompressionSessionWaitForAsynchronousFrames(decodeSession), noErr)
        XCTAssertEqual(output.status, noErr)
        let decoded = try XCTUnwrap(output.image)
        CVPixelBufferLockBaseAddress(decoded, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        let decodedY = CVPixelBufferGetBaseAddressOfPlane(decoded, 0)!.assumingMemoryBound(to: UInt8.self)
        let decodedStride = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        for (index, level) in levels.enumerated() {
            XCTAssertEqual(Double(decodedY[32 * decodedStride + index * 32 + 16]),
                           Double(level), accuracy: 3, "Grayscale step \(index)")
        }
    }
}

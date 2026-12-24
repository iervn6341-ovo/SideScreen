import XCTest
import ScreenCaptureKit
import VideoToolbox
@testable import SideScreen

final class VideoEncoderDarkSceneTests: XCTestCase {
    func testHEVCDarkGradientsAt60FPS() throws { try compare(codec: kCMVideoCodecType_HEVC, fps: 60) }
    func testHEVCDarkGradientsAt120FPS() throws { try compare(codec: kCMVideoCodecType_HEVC, fps: 120) }
    func testAVCDarkGradientsAt60FPS() throws { try compare(codec: kCMVideoCodecType_H264, fps: 60) }

    func testTenBitDarkDetailRoundTrip() throws {
        let eight = try roundTrip(codec: kCMVideoCodecType_HEVC, quality: 0.85, fps: 120, precision: 8)
        let ten = try roundTrip(codec: kCMVideoCodecType_HEVC, quality: 0.85, fps: 120, precision: 10)
        print("Shadow precision roundtrip (8-bit-equivalent MAE): 8bit=\(eight), 10bit=\(ten)")
        XCTAssertLessThan(ten.error, eight.error * 0.65)
    }

    private func compare(codec: CMVideoCodecType, fps: Int32) throws {
        let oldMedium = try roundTrip(codec: codec, quality: 0.8, fps: fps)
        let medium = try roundTrip(codec: codec,
            quality: VideoEncoder.compressionQuality(for: "medium", gamingBoost: false), fps: fps)
        let high = try roundTrip(codec: codec,
            quality: VideoEncoder.compressionQuality(for: "high", gamingBoost: false), fps: fps)
        // Compare decoded pixels, not just configured property values. Allow
        // small platform encoder differences without accepting a regression.
        XCTAssertLessThanOrEqual(medium.error, oldMedium.error + 0.01)
        XCTAssertLessThanOrEqual(high.error, medium.error + 0.01)
        XCTAssertLessThan(medium.error, 0.15)
        print("Dark scene codec=\(codec) fps=\(fps): old=\(oldMedium), medium=\(medium), high=\(high)")
    }

    private final class Output {
        var sample: CMSampleBuffer?
        var image: CVPixelBuffer?
        var status: OSStatus = noErr
    }

    /// Synthetic dim wall with two-code-value texture and a bright corner.
    /// This measures compression error, not Samsung panel behavior or Wi-Fi.
    private func roundTrip(codec: CMVideoCodecType, quality: Float, fps: Int32, precision: Int = 0) throws -> (error: Double, bytes: Int) {
        let output = Output()
        let context = Unmanaged.passUnretained(output).toOpaque()
        var encoder: VTCompressionSession?
        let created = VTCompressionSessionCreate(
            allocator: nil, width: 1920, height: 1200, codecType: codec,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary, imageBufferAttributes: nil,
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
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_ProfileLevel, codec == kCMVideoCodecType_HEVC ? (precision == 10 ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) : kVTProfileLevel_H264_Main_AutoLevel),
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber),
            (kVTCompressionPropertyKey_AverageBitRate, 75_000_000 as CFNumber)
        ]
        for (key, value) in properties {
            XCTAssertEqual(VTSessionSetProperty(session, key: key, value: value), noErr, "\(key)")
        }
        // Some hardware encoders reject zero frame delay; the production
        // encoder treats this as an optional latency hint as well.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        XCTAssertEqual(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: quality as CFNumber), noErr)
        let pixelFormat = precision == 10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : StreamColorPolicy.pixelFormat
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 1920, 1200, pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        let source = try XCTUnwrap(buffer)
        func reference(_ x: Int, _ y: Int) -> Double {
            let value = 20.0 + 34.0 * Double(x) / 1920 + 14.0 * Double(y) / 1200
            // A quarter-code low-contrast texture is lost by an 8-bit intermediate.
            return value + 0.25 * sin(Double(x) / 9) * sin(Double(y) / 11)
        }
        func level(_ x: Int, _ y: Int) -> UInt8 {
            if precision > 0 { return UInt8(reference(x,y).rounded()) }
            if x > 1720 && y > 1000 { return 235 }
            let gradient = 20.0 + 34.0 * Double(x) / 1920 + 14.0 * Double(y) / 1200
            let texture = 2.0 * sin(Double(x) / 9) * sin(Double(y) / 11)
            return UInt8((gradient + texture).rounded())
        }
        CVPixelBufferLockBaseAddress(source, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(source, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        for row in 0..<1200 {
            for column in 0..<1920 { y[row * stride + column] = level(column, row) }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(source, 1)!, 128,
               CVPixelBufferGetBytesPerRowOfPlane(source, 1) * 600)
        if precision == 10 {
            let words = CVPixelBufferGetBaseAddressOfPlane(source,0)!.assumingMemoryBound(to:UInt16.self)
            let wordStride = CVPixelBufferGetBytesPerRowOfPlane(source,0)/2
            for row in 0..<1200 { for col in 0..<1920 { words[row*wordStride+col] = UInt16((reference(col,row)*4).rounded())<<6 } }
            let uv = CVPixelBufferGetBaseAddressOfPlane(source,1)!.assumingMemoryBound(to:UInt16.self)
            for i in 0..<(CVPixelBufferGetBytesPerRowOfPlane(source,1)*600/2) { uv[i] = 512<<6 }
        }
        CVPixelBufferUnlockBaseAddress(source, [])
        XCTAssertEqual(VTCompressionSessionEncodeFrame(session, imageBuffer: source,
            presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: fps),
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
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: pixelFormat] as CFDictionary,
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
        var totalError = 0.0
        for row in 0..<1000 {
            for column in 0..<1920 {
                let value: Double
                if precision == 10 {
                    value = Double(CVPixelBufferGetBaseAddressOfPlane(decoded,0)!.assumingMemoryBound(to:UInt16.self)[row*decodedStride/2+column]>>6)/4
                } else { value = Double(decodedY[row*decodedStride+column]) }
                let expected = precision > 0 ? reference(column,row) : Double(level(column,row))
                let error = abs(value-expected)
                totalError += Double(error)
            }
        }
        return (totalError / 1920000, CMSampleBufferGetTotalSampleSize(sample))
    }
}

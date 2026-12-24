import CoreGraphics
import ScreenCaptureKit
import VideoToolbox

/// Preserve desktop sRGB tone values, using a BT.709 YCbCr matrix and video
/// range. The matrix and RGB transfer curve are independent: requesting the
/// macOS BT.709 ICC space lifts near-black code values relative to sRGB,
/// exposing shadow blocks on clients that present those values as sRGB.
enum StreamColorPolicy {
    static let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    static func configureCapture(_ configuration: SCStreamConfiguration, bitDepth: Int = 8) {
        configuration.pixelFormat = bitDepth == 10 ? kCVPixelFormatType_ARGB2101010LEPacked : pixelFormat
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    }

    static var fallbackProperties: CFDictionary {
        [
            CGDisplayStream.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            CGDisplayStream.yCbCrMatrix: CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        ] as CFDictionary
    }

    /// SCK can attach a BT.709 transfer tag even when its CGColorSpace is sRGB.
    /// Match the tags to the sRGB conversion requested above, without changing
    /// the pixel bytes or pretending full-range pixels are limited-range.
    static func labelCapturedBuffer(_ buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey,
            CGColorSpace(name: CGColorSpace.sRGB)!, .shouldPropagate)
    }

    static func configureEncoder(_ session: VTCompressionSession) {
        let properties: [(CFString, CFString)] = [
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        ]
        for (key, value) in properties {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr {
                debugLog("SDR color property \(key) rejected: \(status)")
            }
        }
    }
}

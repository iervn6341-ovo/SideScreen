import ShadowProcessing
import Accelerate
import CoreVideo
import Foundation
import os

/// Shared live control; encoders read a snapshot without touching SwiftUI state.
enum ShadowLiftControl {
    private static let state = OSAllocatedUnfairLock(initialState: 0.0)
    static var amount: Double {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue.isFinite ? min(1, max(0, newValue)) : 0 } }
    }
}

/// Limited-range NV12 shadow lift. Called under VideoEncoder's session lock.
/// Source capture buffers are never modified, so idle repeats do not accumulate
/// the effect. Weak dark luma/chroma artifacts are filtered before tone mapping.
/// Highlights and strong edges are protected; no temporal buffering is used.
final class ShadowLift {
    private let metal: ShadowRestorationMetal?
    private let cpuReferenceMode: Bool
    private var reportedFallback = false

    init(useMetal: Bool = true) {
        metal = useMetal ? ShadowRestorationMetal() : nil
        cpuReferenceMode = !useMetal
    }
    private var pool: CVPixelBufferPool?
    private var size = (0, 0)
    private var poolFormat: OSType = 0
    private var lastAmount = -1.0
    private var curve = [Float](repeating: 0, count: 4096)
    private var scratch = [Float]()
    private let rangeWeights: [Float] = (0..<256).map {
        $0 >= 8 ? 0 : exp(-Float($0 * $0) / 12.5)
    }

    static func lookupTable(amount: Double) -> [UInt8] {
        let strength = amount.isFinite ? min(1, max(0, amount)) : 0
        return (0...255).map { code in
            let x = Double(code - 16) / 80
            guard x > 0, x < 1 else { return UInt8(code) }
            // Monotonic for strength in 0...1, zero lift at black and code 96.
            // Smoothly rejoins the identity curve without clipping highlights.
            let lifted = x + strength * 2 * x * pow(1 - x, 2)
            return UInt8(min(255, max(0, (16 + 80 * lifted).rounded())))
        }
    }

    func process(_ source: CVPixelBuffer, amount: Double) -> CVPixelBuffer {
        guard amount.isFinite, amount > 0,
              [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
               kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange].contains(CVPixelBufferGetPixelFormatType(source)),
              CVPixelBufferGetPlaneCount(source) == 2 else { return source }
        let amount = min(1, amount)
        if amount != lastAmount {
            curve = (0..<4096).map { index in
                let code = Double(index) / 16
                let x = (code - 16) / 80
                guard x > 0, x < 1 else { return Float(code) }
                return Float(code + 80 * amount * 2 * x * pow(1 - x, 2))
            }
            lastAmount = amount
        }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if pool == nil || size != (width, height) || poolFormat != format {
            pool = nil
            let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true]
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess else { return source }
            size = (width, height)
            poolFormat = format
        }
        guard let pool else { return source }
        var output: CVPixelBuffer?
        // Bound memory if the hardware encoder retains buffers during a stall.
        let limits = [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &output) == kCVReturnSuccess,
              let output else { return source }
        if let metal, metal.process(source, into: output, amount: amount) {
            CVBufferPropagateAttachments(source, output)
            return output
        }
        // Never interpret P010 words as bytes if the GPU fails. Preserve the
        // original 10-bit frame instead of introducing an 8-bit bottleneck.
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return source }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return source }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return source }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        // Never silently put the 18ms CPU reference filter on the live path.
        // If Metal is unavailable, retain the previous low-cost tone mapping.
        if !cpuReferenceMode {
            if !reportedFallback {
                NSLog("SideScreen: Metal shadow restoration unavailable; using tone-only fallback")
                reportedFallback = true
            }
            var inputY = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(source, 0),
                height: vImagePixelCount(height), width: vImagePixelCount(width),
                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(source, 0))
            var outputY = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(output, 0),
                height: vImagePixelCount(height), width: vImagePixelCount(width),
                rowBytes: CVPixelBufferGetBytesPerRowOfPlane(output, 0))
            let table = Self.lookupTable(amount: amount)
            let status = table.withUnsafeBufferPointer {
                vImageTableLookUp_Planar8(&inputY, &outputY, $0.baseAddress!, vImage_Flags(kvImageNoFlags))
            }
            guard status == kvImageNoError else { return source }
            for row in 0..<CVPixelBufferGetHeightOfPlane(source, 1) {
                memcpy(CVPixelBufferGetBaseAddressOfPlane(output, 1)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(output, 1)),
                       CVPixelBufferGetBaseAddressOfPlane(source, 1)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(source, 1)), width)
            }
            CVBufferPropagateAttachments(source, output)
            return output
        }
        if scratch.count != width * height {
            scratch = [Float](repeating: 0, count: width * height)
        }
        let guide = CVPixelBufferGetBaseAddressOfPlane(source, 0)!.assumingMemoryBound(to: UInt8.self)
        scratch.withUnsafeMutableBufferPointer { temporary in
            rangeWeights.withUnsafeBufferPointer { weights in
                curve.withUnsafeBufferPointer { tone in
                    for plane in 0..<2 {
                        let channels = plane == 0 ? 1 : 2
                        SSRestoreShadows(
                            CVPixelBufferGetBaseAddressOfPlane(source, plane)!.assumingMemoryBound(to: UInt8.self),
                            CVPixelBufferGetBytesPerRowOfPlane(source, plane),
                            CVPixelBufferGetBaseAddressOfPlane(output, plane)!.assumingMemoryBound(to: UInt8.self),
                            CVPixelBufferGetBytesPerRowOfPlane(output, plane),
                            Int32(CVPixelBufferGetWidthOfPlane(source, plane)),
                            Int32(CVPixelBufferGetHeightOfPlane(source, plane)), Int32(channels),
                            guide, CVPixelBufferGetBytesPerRowOfPlane(source, 0),
                            temporary.baseAddress!, weights.baseAddress!, tone.baseAddress!,
                            Float(0.6 + 0.4 * amount))
                    }
                }
            }
        }
        CVBufferPropagateAttachments(source, output)
        return output
    }
}

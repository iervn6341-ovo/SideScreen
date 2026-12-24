import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

struct Bits {
    var bytes: [UInt8]; var bit = 0
    mutating func read(_ n: Int) -> Int {
        var v = 0
        for _ in 0..<n { guard bit < bytes.count * 8 else { return -1 }; v = (v << 1) | Int((bytes[bit / 8] >> (7 - bit % 8)) & 1); bit += 1 }
        return v
    }
    mutating func ue() -> Int {
        var n = 0
        while true { let v = read(1); if v < 0 || n > 24 { return -1 }; if v == 1 { break }; n += 1 }
        let suffix = read(n); return suffix < 0 ? -1 : (1 << n) - 1 + suffix
    }
}
func chroma(_ nal: [UInt8]) -> Int {
    var rbsp: [UInt8] = []; var zeros = 0
    for b in nal.dropFirst(2) {
        if zeros >= 2 && b == 3 { zeros = 0; continue }
        rbsp.append(b); zeros = b == 0 ? zeros + 1 : 0
    }
    var bits = Bits(bytes: rbsp)
    _ = bits.read(4); let layers = bits.read(3); _ = bits.read(1)
    guard (0...6).contains(layers) else { return -1 }
    // general_profile_tier_level: 88 profile bits + 8 level bits
    for _ in 0..<12 { _ = bits.read(8) }
    var flags: [(Int, Int)] = []
    for _ in 0..<layers { flags.append((bits.read(1), bits.read(1))) }
    if layers > 0 { _ = bits.read((8 - layers) * 2) }
    for f in flags { if f.0 == 1 { for _ in 0..<11 { _ = bits.read(8) } }; if f.1 == 1 { _ = bits.read(8) } }
    _ = bits.ue() // sps_seq_parameter_set_id
    return bits.ue() // chroma_format_idc: 1=420, 2=422, 3=444
}
final class ResultBox { var chroma: Int? }
for profile in [kVTProfileLevel_HEVC_Main_AutoLevel, "HEVC_Main444_AutoLevel" as CFString] {
    let result = ResultBox()
    var session: VTCompressionSession?
    let create = VTCompressionSessionCreate(allocator: nil, width: 320, height: 240,
        codecType: kCMVideoCodecType_HEVC,
        encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
        imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                               kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
        compressedDataAllocator: nil, outputCallback: { ref, _, status, _, sample in
            guard status == noErr, let ref, let sample, let format = CMSampleBufferGetFormatDescription(sample) else { return }
            let box = Unmanaged<ResultBox>.fromOpaque(ref).takeUnretainedValue()
            for index in 0..<3 {
                var pointer: UnsafePointer<UInt8>?; var size = 0; var count = 0; var length: Int32 = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: &length) == noErr, let pointer, size > 2 {
                    let nal = Array(UnsafeBufferPointer(start: pointer, count: size))
                    if (nal[0] >> 1) & 63 == 33 { box.chroma = chroma(nal) }
                }
            }
        }, refcon: Unmanaged.passUnretained(result).toOpaque(), compressionSessionOut: &session)
    guard create == noErr, let session else { print("profile=\(profile) create=\(create)"); continue }
    let set = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
    _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    let prepare = set == noErr ? VTCompressionSessionPrepareToEncodeFrames(session) : set
    var hw: CFTypeRef?
    let read = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil, valueOut: &hw)
    var pixel: CVPixelBuffer?
    let allocation = CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
    var encode: OSStatus = -1
    if allocation == kCVReturnSuccess, let pixel {
        CVPixelBufferLockBaseAddress(pixel, [])
        let base = CVPixelBufferGetBaseAddress(pixel)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        for y in 0..<240 { for x in 0..<320 {
            let offset = y * stride + x * 4
            base[offset] = x % 2 == 0 ? 255 : 0; base[offset+1] = y % 2 == 0 ? 255 : 0
            base[offset+2] = x % 2 == 1 ? 255 : 0; base[offset+3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        encode = VTCompressionSessionEncodeFrame(session, imageBuffer: pixel, presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 60), frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil)
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }
    print("profile=\(profile) create=\(create) set=\(set) prepare=\(prepare) hwRead=\(read) hardware=\(String(describing: hw)) encode=\(encode) SPS.chroma_format_idc=\(String(describing: result.chroma))")
    VTCompressionSessionInvalidate(session)
}

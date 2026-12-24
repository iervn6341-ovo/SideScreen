// Compiled with the actual VideoDecoder class from the iOS source, on macOS.
let testDecoder = VideoDecoder()
func check(_ codec: CMVideoCodecType) {
    testDecoder.setCodec(codec == kCMVideoCodecType_HEVC ? .hevc : .h264)
    let decoded = DispatchSemaphore(value: 0)
    testDecoder.onImage = { image, _, _ in
        precondition(CVPixelBufferGetWidth(image) == 320 && CVPixelBufferGetHeight(image) == 240)
        decoded.signal()
    }
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: nil, width: 320, height: 240, codecType: codec,
        encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
        imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: { _, _, error, _, sample in
            precondition(error == noErr)
            guard let sample, let format = CMSampleBufferGetFormatDescription(sample),
                  let block = CMSampleBufferGetDataBuffer(sample) else { fatalError("Missing sample") }
            let hevc = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
            var access = Data()
            for index in 0..<(hevc ? 3 : 2) {
                var pointer: UnsafePointer<UInt8>?;var size=0;var count=0;var length:Int32=0
                let result = hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex:index, parameterSetPointerOut:&pointer, parameterSetSizeOut:&size, parameterSetCountOut:&count, nalUnitHeaderLengthOut:&length)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex:index, parameterSetPointerOut:&pointer, parameterSetSizeOut:&size, parameterSetCountOut:&count, nalUnitHeaderLengthOut:&length)
                precondition(result == noErr && length == 4)
                access.append(contentsOf: [0,0,0,1]);access.append(pointer!,count:size)
            }
            var data=Data(count:CMBlockBufferGetDataLength(block))
            let copy=data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset:0, dataLength:$0.count, destination:$0.baseAddress!) }
            precondition(copy == noErr)
            var offset=0
            while offset+4 <= data.count {
                let size=data[offset..<(offset+4)].reduce(0) { ($0 << 8) | Int($1) };offset+=4
                precondition(size > 0 && offset+size <= data.count)
                access.append(contentsOf:[0,0,0,1]);access.append(data[offset..<(offset+size)]);offset+=size
            }
            testDecoder.decode(access,isSync:true)
        }, refcon:nil, compressionSessionOut:&session)
    precondition(status == noErr)
    let encoder=session!
    _ = VTSessionSetProperty(encoder,key:kVTCompressionPropertyKey_RealTime,value:kCFBooleanTrue)
    _ = VTSessionSetProperty(encoder,key:kVTCompressionPropertyKey_AllowFrameReordering,value:kCFBooleanFalse)
    var buffer:CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil,320,240,kCVPixelFormatType_32BGRA,
        [kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&buffer) == kCVReturnSuccess)
    CVPixelBufferLockBaseAddress(buffer!,[])
    memset(CVPixelBufferGetBaseAddress(buffer!),128,CVPixelBufferGetBytesPerRow(buffer!)*240)
    CVPixelBufferUnlockBaseAddress(buffer!,[])
    precondition(VTCompressionSessionEncodeFrame(encoder,imageBuffer:buffer!,presentationTimeStamp:.zero,
        duration:CMTime(value:1,timescale:60),frameProperties:nil,sourceFrameRefcon:nil,infoFlagsOut:nil) == noErr)
    VTCompressionSessionCompleteFrames(encoder,untilPresentationTimeStamp:.invalid)
    precondition(decoded.wait(timeout:.now()+5) == .success,"No decoded output")
    VTCompressionSessionInvalidate(encoder)
    print("PASS hardware encode -> Annex B -> actual iOS VideoDecoder: \(codec == kCMVideoCodecType_HEVC ? "HEVC" : "H264") 320x240")
}
check(kCMVideoCodecType_HEVC)
check(kCMVideoCodecType_H264)
check(kCMVideoCodecType_HEVC)
testDecoder.reset()
print("PASS codec switching at identical dimensions; macOS host test, not an iPad device test")

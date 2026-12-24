import XCTest
import CoreVideo
import ScreenCaptureKit
import VideoToolbox
@testable import SideScreen

final class TenBitPipelineTests: XCTestCase {
    private func rgb(width: Int = 512, height: Int = 64) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_ARGB2101010LEPacked,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &result), kCVReturnSuccess)
        return try XCTUnwrap(result)
    }

    func testRGB10ConversionPreservesSubEightBitStepsAndColorMatrix() throws {
        let buffer = try rgb()
        CVPixelBufferLockBaseAddress(buffer, [])
        let words = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)/4
        for y in 0..<64 { for x in 0..<512 {
            let c = UInt32(x % 256)
            words[y*stride+x] = 0xc0000000 | (c<<20) | (c<<10) | c
        } }
        // Solid red, green, blue 2x2 patches distinguish RGB from BGR mistakes.
        for (index, value) in [UInt32(0xfff00000), 0xc00ffc00, 0xc00003ff].enumerated() {
            for y in 0..<2 { for x in 0..<2 { words[y*stride+index*2+x] = value } }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let converter = try XCTUnwrap(TenBitConverter())
        let converted = try XCTUnwrap(converter.convert(buffer))
        CVPixelBufferLockBaseAddress(converted, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(converted, .readOnly) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(converted,0)!.assumingMemoryBound(to: UInt16.self)
        let row = CVPixelBufferGetBytesPerRowOfPlane(converted,0)/2
        for (index, weight) in [0.2126, 0.7152, 0.0722].enumerated() {
            XCTAssertEqual(Double(luma[index*2]>>6), (64+876*weight).rounded(), accuracy: 1)
        }
        var values = Set<UInt16>()
        for x in 0..<256 {
            let value = luma[2*row+x]
            XCTAssertEqual(value & 63, 0)
            XCTAssertEqual(Double(value>>6), (64+876*Double(x)/1023).rounded(), accuracy: 1)
            values.insert(value)
        }
        XCTAssertGreaterThan(values.count, 200) // 8-bit would retain only ~56 steps here.
    }

    func testP010ShadowLiftPreservesHighlightsAndLowBits() throws {
        let converter = try XCTUnwrap(TenBitConverter())
        let buffer = try rgb()
        CVPixelBufferLockBaseAddress(buffer, [])
        let p = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)/4
        for y in 0..<64 { for x in 0..<512 {
            let c = UInt32(x < 256 ? x : 800)
            p[y*stride+x] = 0xc0000000 | c<<20 | c<<10 | c
        } }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let source = try XCTUnwrap(converter.convert(buffer))
        let output = ShadowLift().process(source, amount: 0.6)
        XCTAssertFalse(source === output)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(output), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(source,.readOnly); CVPixelBufferLockBaseAddress(output,.readOnly)
        defer { CVPixelBufferUnlockBaseAddress(source,.readOnly); CVPixelBufferUnlockBaseAddress(output,.readOnly) }
        let a=CVPixelBufferGetBaseAddressOfPlane(source,0)!.assumingMemoryBound(to:UInt16.self)
        let b=CVPixelBufferGetBaseAddressOfPlane(output,0)!.assumingMemoryBound(to:UInt16.self)
        let sa=CVPixelBufferGetBytesPerRowOfPlane(source,0)/2, sb=CVPixelBufferGetBytesPerRowOfPlane(output,0)/2
        var steps=Set<UInt16>()
        for x in 0..<512 {
            XCTAssertEqual(b[32*sb+x]&63,0)
            if x>=256 { XCTAssertEqual(a[32*sa+x],b[32*sb+x]) }
            else { steps.insert(b[32*sb+x]) }
        }
        XCTAssertGreaterThan(steps.count,150)
        XCTAssertGreaterThan(b[32*sb+80],a[32*sa+80])
        XCTAssertTrue(ShadowLift().process(source,amount:0) === source)
    }

    func testCaptureAndAVCFallbackPolicy() {
        let config=SCStreamConfiguration()
        StreamColorPolicy.configureCapture(config,bitDepth:10)
        XCTAssertEqual(config.pixelFormat,kCVPixelFormatType_ARGB2101010LEPacked)
        XCTAssertEqual(config.colorSpaceName,CGColorSpace.sRGB)
        let avc=VideoEncoder(width:320,height:240,codec:.h264,bitDepth:10)
        XCTAssertEqual(avc.bitDepth,8)
        XCTAssertTrue(avc.isReady)
    }

    func testProcessingAndEncoderLatencyAt120FPS() throws {
        let source=try rgb(width:1920,height:1200)
        CVPixelBufferLockBaseAddress(source,[])
        let words=CVPixelBufferGetBaseAddress(source)!.assumingMemoryBound(to:UInt32.self)
        let stride=CVPixelBufferGetBytesPerRow(source)/4
        for y in 0..<1200 { for x in 0..<1920 {
            let c=UInt32(20+x%180+y%80)
            words[y*stride+x]=0xc0000000 | c<<20 | c<<10 | c
        } }
        CVPixelBufferUnlockBaseAddress(source,[])
        let converter=try XCTUnwrap(TenBitConverter())
        let p010=try XCTUnwrap(converter.convert(source))
        var eight:CVPixelBuffer?
        CVPixelBufferCreate(nil,1920,1200,StreamColorPolicy.pixelFormat,
            [kCVPixelBufferIOSurfacePropertiesKey:[:],kCVPixelBufferMetalCompatibilityKey:true] as CFDictionary,&eight)
        let nv12=try XCTUnwrap(eight)
        CVPixelBufferLockBaseAddress(p010,.readOnly);CVPixelBufferLockBaseAddress(nv12,[])
        for plane in 0..<2 {
            let a=CVPixelBufferGetBaseAddressOfPlane(p010,plane)!.assumingMemoryBound(to:UInt16.self)
            let b=CVPixelBufferGetBaseAddressOfPlane(nv12,plane)!.assumingMemoryBound(to:UInt8.self)
            let sa=CVPixelBufferGetBytesPerRowOfPlane(p010,plane)/2,sb=CVPixelBufferGetBytesPerRowOfPlane(nv12,plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(p010,plane) { for x in 0..<1920 { b[y*sb+x]=UInt8(min(255,(Int(a[y*sa+x])+128)>>8)) } }
        }
        CVPixelBufferUnlockBaseAddress(p010,.readOnly);CVPixelBufferUnlockBaseAddress(nv12,[])
        let previous=ShadowLiftControl.amount;ShadowLiftControl.amount=0.6
        defer { ShadowLiftControl.amount=previous }
        for depth in [8,10] {
            let lift=ShadowLift();var processing=[Double]()
            for i in 0..<110 {
                let t=DispatchTime.now().uptimeNanoseconds
                let input=depth == 10 ? try XCTUnwrap(converter.convert(source)) : nv12
                let output=lift.process(input,amount:0.6)
                withExtendedLifetime(output) {}
                if i>=10 { processing.append(Double(DispatchTime.now().uptimeNanoseconds-t)/1e6) }
            }
            processing.sort()
            print("GPU \(depth)-bit conversion+restoration mean=\(processing.reduce(0,+)/Double(processing.count))ms p95=\(processing[95])ms")
            let encoder=VideoEncoder(width:1920,height:1200,bitDepth:depth,bitrateMbps:75,quality:"medium",frameRate:120)
            XCTAssertEqual(encoder.bitDepth,depth)
            let lock=NSLock();var latency=[Double]();var frames=Data()
            encoder.onEncodedFrame={ data,timestamp,_ in
                lock.lock();defer { lock.unlock() }
                latency.append(Double(DispatchTime.now().uptimeNanoseconds-timestamp)/1e6)
                var count=UInt32(data.count).bigEndian
                withUnsafeBytes(of:&count) { frames.append(contentsOf:$0) };frames.append(data)
            }
            let start=DispatchTime.now().uptimeNanoseconds
            for i in 0..<240 {
                let due=start+UInt64(i)*8_333_333
                let now=DispatchTime.now().uptimeNanoseconds
                if now<due { Thread.sleep(forTimeInterval:Double(due-now)/1e9) }
                encoder.encode(pixelBuffer:depth == 10 ? source : nv12,
                    presentationTimeStamp:CMTime(value:Int64(i),timescale:120))
            }
            Thread.sleep(forTimeInterval:0.2)
            lock.lock();let measured=Array(latency.dropFirst(20)).sorted();let count=latency.count;let saved=frames;lock.unlock()
            XCTAssertGreaterThan(count,200)
            print("ENCODE \(depth)-bit outputs=\(count)/240 mean=\(measured.reduce(0,+)/Double(measured.count))ms p95=\(measured[Int(Double(measured.count-1)*0.95)])ms (includes GPU)")
            try FileManager.default.createDirectory(atPath:"/tmp/sidescreen-bitdepth",withIntermediateDirectories:true)
            try saved.write(to:URL(fileURLWithPath:"/tmp/sidescreen-bitdepth/bench\(depth).frames"))
        }
    }

    func testProductionEncoderEmitsMain10() throws {
        let source=try rgb()
        CVPixelBufferLockBaseAddress(source,[])
        memset(CVPixelBufferGetBaseAddress(source)!,0,CVPixelBufferGetBytesPerRow(source)*64)
        CVPixelBufferUnlockBaseAddress(source,[])
        let encoder=VideoEncoder(width:512,height:64,bitDepth:10)
        XCTAssertEqual(encoder.bitDepth,10)
        XCTAssertTrue(encoder.isReady)
        let done=expectation(description:"Main10 hardware output")
        encoder.onEncodedFrame = { data,_,keyframe in
            XCTAssertTrue(keyframe)
            let bytes=[UInt8](data)
            var nals=[[UInt8]](); var starts=[Int]()
            for i in 0..<(bytes.count-3) where Array(bytes[i..<i+4]) == [0,0,0,1] { starts.append(i) }
            for (i,start) in starts.enumerated() {
                nals.append(Array(bytes[(start+4)..<(i+1<starts.count ? starts[i+1] : bytes.count)]))
            }
            // HEVC SPS: NAL header(2), sps_video_parameter_set_id/max_sub_layers(1),
            // profile_tier_level's general_profile_idc occupies low five bits.
            let sps=nals.first { ($0[0]>>1)&63 == 33 }
            XCTAssertNotNil(sps)
            if let sps, sps.count>3 { XCTAssertEqual(sps[3]&31,2) }
            done.fulfill()
        }
        encoder.requestKeyframe()
        encoder.encode(pixelBuffer:source,presentationTimeStamp:.zero)
        wait(for:[done],timeout:5)
        withExtendedLifetime(encoder) {}
    }
}

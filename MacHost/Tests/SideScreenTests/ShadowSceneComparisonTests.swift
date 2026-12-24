import XCTest
import CoreVideo
@testable import SideScreen

/// Opt-in scene replay. Input is a single *unprocessed* P010 frame, so both
/// algorithms see identical pixels. No capture/decoder/compositor variability.
final class ShadowSceneComparisonTests: XCTestCase {
    func testSceneReplay() throws {
        guard let root = ProcessInfo.processInfo.environment["SIDESCREEN_SHADOW_SCENE"] else {
            throw XCTSkip("Set SIDESCREEN_SHADOW_SCENE to an unprocessed 1920x1200 P010 fixture directory")
        }
        let width=1920, height=1200
        func buffer() throws -> CVPixelBuffer {
            var b: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey:[:],kCVPixelBufferMetalCompatibilityKey:true] as CFDictionary,&b),kCVReturnSuccess)
            return try XCTUnwrap(b)
        }
        let source=try buffer(), old=try buffer(), new=try buffer()
        let raw=try Data(contentsOf:URL(fileURLWithPath:root+"/source.p010"))
        XCTAssertEqual(raw.count,width*height*3)
        guard raw.count==width*height*3 else { return }
        CVPixelBufferLockBaseAddress(source,[])
        raw.withUnsafeBytes { bytes in
            var offset=0
            for plane in 0..<2 { for row in 0..<CVPixelBufferGetHeightOfPlane(source,plane) {
                memcpy(CVPixelBufferGetBaseAddressOfPlane(source,plane)!.advanced(by:row*CVPixelBufferGetBytesPerRowOfPlane(source,plane)),bytes.baseAddress!.advanced(by:offset),width*2)
                offset+=width*2
            } }
        }
        CVPixelBufferUnlockBaseAddress(source,[])
        let legacy=try XCTUnwrap(LegacyShadowRestorationMetal()), guided=try XCTUnwrap(ShadowRestorationMetal())
        var results=[[String:Any]]()
        for amount in [0.3,0.64,1.0] {
            var timings=[[Double](),[Double]()]
            var gpuTimes=[[Double](),[Double]()]
            // Interleave to share thermal/GPU load conditions, discard warmup.
            for i in 0..<70 {
                for index in (i%2==0 ? [0,1] : [1,0]) {
                    let start=DispatchTime.now().uptimeNanoseconds
                    let success=index==0 ? legacy.process(source,into:old,amount:amount) : guided.process(source,into:new,amount:amount)
                    let elapsed=Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
                    XCTAssertTrue(success)
                    if i>=10 {
                        timings[index].append(elapsed)
                        gpuTimes[index].append(index==0 ? legacy.lastGPUTimeMilliseconds : guided.lastGPUTimeMilliseconds)
                    }
                }
            }
            for (name,b) in [("old",old),("new",new)] {
                CVPixelBufferLockBaseAddress(b,.readOnly)
                var output=Data()
                for plane in 0..<2 { for row in 0..<CVPixelBufferGetHeightOfPlane(b,plane) {
                    output.append(CVPixelBufferGetBaseAddressOfPlane(b,plane)!.advanced(by:row*CVPixelBufferGetBytesPerRowOfPlane(b,plane)).assumingMemoryBound(to:UInt8.self),count:width*2)
                } }
                CVPixelBufferUnlockBaseAddress(b,.readOnly)
                try output.write(to:URL(fileURLWithPath:root+"/\(name)-\(Int(amount*100)).p010"))
            }
            var entry:[String:Any]=["amount":amount]
            for (i,name) in ["old","new"].enumerated() {
                let t=timings[i].sorted();let g=gpuTimes[i].sorted()
                let wallMean: Double = t.reduce(0,+)/Double(t.count)
                let gpuMean: Double = g.reduce(0,+)/Double(g.count)
                let stats: [String: Double] = ["gpuMeanMs":gpuMean,
                    "gpuP95Ms":g[Int(Double(g.count)*0.95)], "meanMs":wallMean,
                    "medianMs":t[t.count/2], "p95Ms":t[Int(Double(t.count)*0.95)]]
                entry[name]=stats
            }
            results.append(entry)
        }
        let json=try JSONSerialization.data(withJSONObject:results,options:[.prettyPrinted,.sortedKeys])
        try json.write(to:URL(fileURLWithPath:root+"/timings.json"))
        print(String(data:json,encoding:.utf8)!)
    }
}

import CoreVideo
import Metal

/// SDR sRGB RGB10A2 -> limited-range BT.709 P010. No transfer-function change,
/// no 8-bit intermediate, no CPU pixel copy. Called on the encoder queue.
final class TenBitConverter {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var cache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var size = (0, 0)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let function = library.makeFunction(name: "rgbToP010"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device; self.queue = queue; self.pipeline = pipeline
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else { return nil }
    }

    func convert(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange { return source }
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_ARGB2101010LEPacked,
              let cache else { return nil }
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard w % 2 == 0, h % 2 == 0 else { return nil }
        if pool == nil || size != (w, h) {
            pool = nil
            let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
            size = (w, h)
        }
        var result: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool,
            [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary, &result) == kCVReturnSuccess,
              let output = result else { return nil }
        var rgb: CVMetalTexture?, y: CVMetalTexture?, uv: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, source, nil, .bgr10a2Unorm, w, h, 0, &rgb) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, output, nil, .r16Unorm, w, h, 0, &y) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, output, nil, .rg16Unorm, w/2, h/2, 1, &uv) == kCVReturnSuccess,
              let rgb, let y, let uv, let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { return nil }
        let success = withExtendedLifetime((rgb, y, uv)) {
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(CVMetalTextureGetTexture(rgb), index: 0)
            encoder.setTexture(CVMetalTextureGetTexture(y), index: 1)
            encoder.setTexture(CVMetalTextureGetTexture(uv), index: 2)
            encoder.dispatchThreads(MTLSize(width: w/2, height: h/2, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            encoder.endEncoding(); command.commit(); command.waitUntilCompleted()
            return command.status == .completed
        }
        guard success else { return nil }
        StreamColorPolicy.labelCapturedBuffer(output)
        CVBufferSetAttachment(output, kCVImageBufferChromaLocationTopFieldKey,
            kCVImageBufferChromaLocation_Center, .shouldPropagate)
        return output
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void rgbToP010(texture2d<float,access::read> rgb [[texture(0)]],
                         texture2d<float,access::write> y [[texture(1)]],
                         texture2d<float,access::write> uv [[texture(2)]],
                         uint2 p [[thread_position_in_grid]]) {
        if(p.x>=uv.get_width() || p.y>=uv.get_height()) return;
        float2 chroma=0;
        for(uint dy=0;dy<2;dy++) for(uint dx=0;dx<2;dx++) {
            uint2 q=p*2+uint2(dx,dy);
            float3 c=clamp(rgb.read(q).rgb,0.f,1.f);
            float l=dot(c,float3(.2126f,.7152f,.0722f));
            y.write(float4(round(64.f+876.f*l)*64.f/65535.f),q);
            chroma+=float2((c.b-l)/1.8556f,(c.r-l)/1.5748f);
        }
        float2 code=round(512.f+896.f*chroma*.25f);
        uv.write(float4(code*64.f/65535.f,0,1),p);
    }
    """
}

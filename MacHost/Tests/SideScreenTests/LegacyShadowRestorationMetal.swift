// Frozen pre-guided-filter implementation, used only for A/B regression measurements.
import CoreVideo
import Metal

/// Single-frame GPU restoration. A synchronous completion prevents the encoder
/// reading an unfinished surface; no additional frames are queued or retained.
final class LegacyShadowRestorationMetal {
    private(set) var lastGPUTimeMilliseconds = 0.0
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let deblock: MTLComputePipelineState
    private let restore: MTLComputePipelineState
    private var cache: CVMetalTextureCache?
    private var temporary: [MTLTexture] = []
    private var size = (0, 0)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let first = library.makeFunction(name: "deblock"),
              let second = library.makeFunction(name: "restore"),
              let deblock = try? device.makeComputePipelineState(function: first),
              let restore = try? device.makeComputePipelineState(function: second) else { return nil }
        self.device = device; self.queue = queue
        self.deblock = deblock; self.restore = restore
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else { return nil }
    }

    private func texture(_ buffer: CVPixelBuffer, _ plane: Int) -> CVMetalTexture? {
        var result: CVMetalTexture?
        guard let cache,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil,
                CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    ? (plane == 0 ? .r16Unorm : .rg16Unorm) : (plane == 0 ? .r8Unorm : .rg8Unorm),
                CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
                plane, &result) == kCVReturnSuccess else { return nil }
        return result
    }

    func process(_ source: CVPixelBuffer, into output: CVPixelBuffer, amount: Double) -> Bool {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        if size != (width, height) {
            temporary.removeAll()
            if let cache { CVMetalTextureCacheFlush(cache, 0) }
            for plane in 0..<2 {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: plane == 0 ? .r16Float : .rg16Float,
                    width: CVPixelBufferGetWidthOfPlane(source, plane),
                    height: CVPixelBufferGetHeightOfPlane(source, plane), mipmapped: false)
                descriptor.storageMode = .private
                descriptor.usage = [.shaderRead, .shaderWrite]
                guard let texture = device.makeTexture(descriptor: descriptor) else { return false }
                temporary.append(texture)
            }
            size = (width, height)
        }
        guard let sy = texture(source, 0), let suv = texture(source, 1),
              let dy = texture(output, 0), let duv = texture(output, 1),
              let command = queue.makeCommandBuffer() else { return false }
        let inputs = [sy, suv], outputs = [dy, duv]
        // Keep CVMetalTexture wrappers alive until the GPU has completed.
        return withExtendedLifetime((inputs, outputs)) {
            for plane in 0..<2 {
                for pass in 0..<2 {
                    guard let encoder = command.makeComputeCommandEncoder() else { return false }
                    encoder.setComputePipelineState(pass == 0 ? deblock : restore)
                    encoder.setTexture(CVMetalTextureGetTexture(inputs[plane]), index: 0)
                    encoder.setTexture(CVMetalTextureGetTexture(sy), index: 1)
                    encoder.setTexture(temporary[plane], index: 2)
                    encoder.setTexture(CVMetalTextureGetTexture(outputs[plane]), index: 3)
                    var parameters = SIMD4<Float>(Float(amount), Float(plane),
                        CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? 65535.0 / 256.0 : 255.0,
                        CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? 4 : 1)
                    encoder.setBytes(&parameters, length: MemoryLayout.size(ofValue: parameters), index: 0)
                    encoder.dispatchThreads(MTLSize(width: temporary[plane].width, height: temporary[plane].height, depth: 1),
                                            threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
                    encoder.endEncoding()
                }
            }
            command.commit()
            command.waitUntilCompleted()
            lastGPUTimeMilliseconds = max(0, command.gpuEndTime - command.gpuStartTime) * 1000
            return command.status == .completed
        }
    }

    // Bilateral range/spatial weighting: Tomasi & Manduchi, ICCV 1998.
    // Weak-step detection is our conservative grid-independent heuristic,
    // not the codec's in-loop deblocking filter. All math precedes quantization.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    float4 at(texture2d<float, access::read> t, int2 p,float factor) {
        return t.read(uint2(clamp(p,int2(0),int2(t.get_width()-1,t.get_height()-1))))*factor;
    }
    float guideY(texture2d<float, access::read> g,int2 p,int scale,float factor) {
        int2 q=p*scale; float y=at(g,q,factor).r;
        if(scale==2) y=max(max(y,at(g,q+int2(1,0),factor).r),
                          max(at(g,q+int2(0,1),factor).r,at(g,q+int2(1,1),factor).r));
        return y;
    }
    float mask(float y) {
        if(y<=16.f || y>=96.f) return 0.f;
        float t=min(1.f,(96.f-y)/64.f); return t*t*(3.f-2.f*t);
    }
    float4 correction(texture2d<float, access::read> s, texture2d<float, access::read> g,
                      int2 p,int2 d,int scale,float factor) {
        float4 p2=at(s,p-2*d,factor),p1=at(s,p-d,factor),v=at(s,p,factor),q=at(s,p+d,factor),q1=at(s,p+2*d,factor),q2=at(s,p+3*d,factor);
        float4 jump=q-v;
        bool4 valid=abs(jump)>=2.f && abs(jump)<=6.f && abs(v-p1)<=1.f &&
                    abs(p1-p2)<=1.f && abs(q-q1)<=1.f && abs(q1-q2)<=1.f;
        if(abs(guideY(g,p,scale,factor)-guideY(g,p+d,scale,factor))>6.f) return float4(0);
        return select(float4(0),jump*.25f,valid);
    }
    kernel void deblock(texture2d<float, access::read> s [[texture(0)]],
                        texture2d<float, access::read> g [[texture(1)]],
                        texture2d<float, access::write> tmp [[texture(2)]],
                        constant float4 &params [[buffer(0)]],uint2 pos [[thread_position_in_grid]]) {
        if(pos.x>=s.get_width() || pos.y>=s.get_height()) return;
        int2 p=int2(pos); int scale=params.y>0 ? 2:1; float factor=params.z;
        float strength=.6f+.4f*params.x, m=mask(guideY(g,p,scale,factor))*strength;
        float4 v=at(s,p,factor),delta=0;
        if(m>0 && p.x>=3 && p.y>=3 && p.x<int(s.get_width())-3 && p.y<int(s.get_height())-3)
            delta=correction(s,g,p,int2(1,0),scale,factor)+correction(s,g,p,int2(-1,0),scale,factor)
                 +correction(s,g,p,int2(0,1),scale,factor)+correction(s,g,p,int2(0,-1),scale,factor);
        tmp.write(v+clamp(delta,-1.5f,1.5f)*m,pos);
    }
    float4 rangeWeight(float4 difference) {
        return select(exp(-difference*difference/12.5f),float4(0),abs(difference)>=8.f);
    }
    kernel void restore(texture2d<float, access::read> s [[texture(0)]],
                        texture2d<float, access::read> g [[texture(1)]],
                        texture2d<float, access::read> tmp [[texture(2)]],
                        texture2d<float, access::write> dst [[texture(3)]],
                        constant float4 &params [[buffer(0)]],uint2 pos [[thread_position_in_grid]]) {
        if(pos.x>=s.get_width() || pos.y>=s.get_height()) return;
        int2 p=int2(pos); int scale=params.y>0 ? 2:1; float factor=params.z;
        float gy=guideY(g,p,scale,factor), m=mask(gy)*(.6f+.4f*params.x);
        float4 original=at(s,p,factor), value=original;
        if(m>0) {
            float4 center=tmp.read(pos),sum=center*4.f,weights=4.f;
            for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
                if(dx==0 && dy==0) continue;
                int2 n=clamp(p+int2(dx,dy),int2(0),int2(s.get_width()-1,s.get_height()-1));
                float4 v=tmp.read(uint2(n));
                float4 weight=rangeWeight(v-center)*(dx!=0 && dy!=0 ? 1.f:2.f);
                if(scale==2) weight*=rangeWeight(float4(guideY(g,n,scale,factor)-gy));
                sum+=weight*v; weights+=weight;
            }
            value=original+m*clamp(sum/weights-original,-2.f,2.f);
        }
        if(scale==1) {
            float x=(value.r-16.f)/80.f;
            if(x>0 && x<1.f) value.r+=80.f*params.x*2.f*x*(1.f-x)*(1.f-x);
        }
        // P010 stores its ten significant bits in the high bits of each word.
        dst.write(round(value*params.w)/(params.w*factor),pos);
    }
    """
}

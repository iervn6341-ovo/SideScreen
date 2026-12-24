import CoreVideo
import Metal

/// Single-frame GPU restoration. A synchronous completion prevents the encoder
/// reading an unfinished surface; no additional frames are queued or retained.
final class ShadowRestorationMetal {
    private(set) var lastGPUTimeMilliseconds = 0.0
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let guideMax: MTLComputePipelineState
    private let deblock: [MTLComputePipelineState]
    private let restore: [MTLComputePipelineState]
    private let guided: [MTLComputePipelineState]
    /// Brightest of the four luma pixels behind each chroma pixel.
    private var chromaGuide: MTLTexture?
    private var guideFormat = MTLPixelFormat.invalid
    private var low: [MTLTexture] = []
    private var cache: CVMetalTextureCache?
    private var temporary: [MTLTexture] = []
    private var size = (0, 0)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let guideMax = Self.pipeline("chromaGuide", device, library),
              let lumaDeblock = Self.pipeline("lumaDeblock", device, library),
              let chromaDeblock = Self.pipeline("chromaDeblock", device, library),
              let lumaRestore = Self.pipeline("lumaRestore", device, library),
              let chromaRestore = Self.pipeline("chromaRestore", device, library) else { return nil }
        let names = ["guidedDownsample", "guidedHorizontal", "guidedCoefficients", "guidedHorizontal", "guidedAverage"]
        let guided = names.compactMap { Self.pipeline($0, device, library) }
        guard guided.count == names.count else { return nil }
        self.guided = guided
        self.guideMax = guideMax
        self.device = device; self.queue = queue
        MetalQueuePriority.raise(queue)
        deblock = [lumaDeblock, chromaDeblock]; restore = [lumaRestore, chromaRestore]
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else { return nil }
    }

    private static func pipeline(_ name: String, _ device: MTLDevice, _ library: MTLLibrary) -> MTLComputePipelineState? {
        library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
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
        let tenBit = CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let sourceFormat: MTLPixelFormat = tenBit ? .r16Unorm : .r8Unorm
        if size != (width, height) || guideFormat != sourceFormat {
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
            low.removeAll()
            for _ in 0..<3 {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                    width: (width + 3) / 4, height: (height + 3) / 4, mipmapped: false)
                descriptor.storageMode = .private
                descriptor.usage = [.shaderRead, .shaderWrite]
                guard let texture = device.makeTexture(descriptor: descriptor) else { return false }
                low.append(texture)
            }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: sourceFormat,
                width: CVPixelBufferGetWidthOfPlane(source, 1), height: CVPixelBufferGetHeightOfPlane(source, 1), mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let guide = device.makeTexture(descriptor: descriptor) else { return false }
            chromaGuide = guide
            guideFormat = sourceFormat
            size = (width, height)
        }
        guard let sy = texture(source, 0), let suv = texture(source, 1),
              let dy = texture(output, 0), let duv = texture(output, 1),
              let chromaGuide, let command = queue.makeCommandBuffer() else { return false }
        // Keep CVMetalTexture wrappers alive until the GPU has completed.
        return withExtendedLifetime([sy, suv, dy, duv]) {
            guard let lumaIn = CVMetalTextureGetTexture(sy), let chromaIn = CVMetalTextureGetTexture(suv),
                  let lumaOut = CVMetalTextureGetTexture(dy), let chromaOut = CVMetalTextureGetTexture(duv),
                  let encoder = command.makeComputeCommandEncoder(dispatchType: .concurrent) else { return false }
            var parameters = SIMD4<Float>(Float(amount), 0, tenBit ? 65535.0 / 256.0 : 255.0, tenBit ? 4 : 1)
            encoder.setBytes(&parameters, length: MemoryLayout.size(ofValue: parameters), index: 0)
            func run(_ pipeline: MTLComputePipelineState, _ textures: [MTLTexture], over target: MTLTexture) {
                encoder.setComputePipelineState(pipeline)
                encoder.setTextures(textures, range: 0..<textures.count)
                encoder.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            }
            // Luma and chroma do not depend on each other after the guide, so
            // their passes run side by side; each barrier ends one step.
            run(deblock[0], [lumaIn, temporary[0]], over: lumaIn)
            run(guideMax, [lumaIn, chromaGuide], over: chromaGuide)
            encoder.memoryBarrier(scope: .textures)
            // Fast Guided Filter (He & Sun 2015), s=4, r=2 in low-res.
            // Moments -> separable box mean -> a,b -> separable mean.
            run(guided[0], [temporary[0], low[0]], over: low[0])
            run(deblock[1], [chromaIn, chromaGuide, temporary[1]], over: chromaIn)
            encoder.memoryBarrier(scope: .textures)
            run(guided[1], [low[0], low[1]], over: low[0])
            run(restore[1], [chromaIn, chromaGuide, temporary[1], chromaOut], over: chromaIn)
            encoder.memoryBarrier(scope: .textures)
            run(guided[2], [low[1], low[2]], over: low[0])
            encoder.memoryBarrier(scope: .textures)
            run(guided[3], [low[2], low[0]], over: low[0])
            encoder.memoryBarrier(scope: .textures)
            run(guided[4], [low[0], low[1]], over: low[0])
            encoder.memoryBarrier(scope: .textures)
            run(restore[0], [lumaIn, temporary[0], low[1], lumaOut], over: lumaIn)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            lastGPUTimeMilliseconds = max(0, command.gpuEndTime - command.gpuStartTime) * 1000
            return command.status == .completed
        }
    }

    // Guided equations: He, Sun & Tang, ECCV 2010; fast coefficient upsampling:
    // He & Sun, arXiv:1505.00996 (2015), Algorithm 2. Own Metal implementation.
    // The shadow mask, bounded residual and fine-detail confidence are our
    // application-specific adaptations, not claims made by those papers.
    // Bilateral range/spatial weighting: Tomasi & Manduchi, ICCV 1998.
    // Weak-step detection is our conservative grid-independent heuristic,
    // not the codec's in-loop deblocking filter. All math precedes quantization.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    // Luma and chroma have their own kernels: luma is one channel and is its
    // own guide, chroma is two and reads a prepared half-size guide. A shared
    // four-channel kernel took several times the GPU time (2026-12-24).
    uint2 inside(texture2d<float, access::read> t, int2 p) {
        return uint2(clamp(p,int2(0),int2(t.get_width()-1,t.get_height()-1)));
    }
    float luma(texture2d<float, access::read> t,int2 p,float factor) { return t.read(inside(t,p)).r*factor; }
    float mask(float y) {
        if(y<=16.f || y>=96.f) return 0.f;
        float t=min(1.f,(96.f-y)/64.f); return t*t*(3.f-2.f*t);
    }
    kernel void chromaGuide(texture2d<float, access::read> y [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            uint2 pos [[thread_position_in_grid]]) {
        int2 q=int2(pos)*2;
        dst.write(float4(max(max(luma(y,q,1.f),luma(y,q+int2(1,0),1.f)),
                             max(luma(y,q+int2(0,1),1.f),luma(y,q+int2(1,1),1.f)))),pos);
    }
    // Weak step between v and q with flat pixels on both sides.
    template<typename T> T weakStep(T p2,T p1,T v,T q,T q1,T q2) {
        T jump=q-v;
        return select(T(0),jump*.25f,abs(jump)>=2.f && abs(jump)<=6.f && abs(v-p1)<=1.f &&
                                     abs(p1-p2)<=1.f && abs(q-q1)<=1.f && abs(q1-q2)<=1.f);
    }
    kernel void lumaDeblock(texture2d<float, access::read> s [[texture(0)]],
                            texture2d<float, access::write> tmp [[texture(1)]],
                            constant float4 &params [[buffer(0)]],uint2 pos [[thread_position_in_grid]]) {
        int2 p=int2(pos); float factor=params.z;
        float v=s.read(pos).r*factor, m=mask(v)*(.6f+.4f*params.x), delta=0;
        if(m>0 && p.x>=3 && p.y>=3 && p.x<int(s.get_width())-3 && p.y<int(s.get_height())-3) {
            for(int axis=0;axis<2;axis++) {
                uint2 d=axis==0 ? uint2(1,0):uint2(0,1);
                float a3=s.read(pos-3*d).r*factor,a2=s.read(pos-2*d).r*factor,a1=s.read(pos-d).r*factor;
                float b1=s.read(pos+d).r*factor,b2=s.read(pos+2*d).r*factor,b3=s.read(pos+3*d).r*factor;
                delta+=weakStep(a2,a1,v,b1,b2,b3)+weakStep(b2,b1,v,a1,a2,a3);
            }
        }
        tmp.write(float4(v+clamp(delta,-1.5f,1.5f)*m),pos);
    }
    kernel void chromaDeblock(texture2d<float, access::read> s [[texture(0)]],
                              texture2d<float, access::read> g [[texture(1)]],
                              texture2d<float, access::write> tmp [[texture(2)]],
                              constant float4 &params [[buffer(0)]],uint2 pos [[thread_position_in_grid]]) {
        int2 p=int2(pos); float factor=params.z;
        float gy=g.read(pos).r*factor, m=mask(gy)*(.6f+.4f*params.x);
        float2 v=s.read(pos).rg*factor, delta=0;
        if(m>0 && p.x>=3 && p.y>=3 && p.x<int(s.get_width())-3 && p.y<int(s.get_height())-3) {
            for(int axis=0;axis<2;axis++) {
                uint2 d=axis==0 ? uint2(1,0):uint2(0,1);
                float2 a3=s.read(pos-3*d).rg*factor,a2=s.read(pos-2*d).rg*factor,a1=s.read(pos-d).rg*factor;
                float2 b1=s.read(pos+d).rg*factor,b2=s.read(pos+2*d).rg*factor,b3=s.read(pos+3*d).rg*factor;
                if(abs(gy-g.read(pos+d).r*factor)<=6.f) delta+=weakStep(a2,a1,v,b1,b2,b3);
                if(abs(gy-g.read(pos-d).r*factor)<=6.f) delta+=weakStep(b2,b1,v,a1,a2,a3);
            }
        }
        tmp.write(float4(v+clamp(delta,-1.5f,1.5f)*m,0,0),pos);
    }
    // Store moments in float32: half precision loses variance in flat shadows.
    kernel void guidedDownsample(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 uint2 p [[thread_position_in_grid]]) {
        if(p.x>=dst.get_width() || p.y>=dst.get_height()) return;
        float mean=0;
        for(uint y=0;y<4;y++) for(uint x=0;x<4;x++)
            mean+=src.read(min(p*4+uint2(x,y),uint2(src.get_width()-1,src.get_height()-1))).r;
        mean/=16.f;
        dst.write(float4(mean,mean*mean,0,0),p);
    }
    kernel void guidedHorizontal(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 uint2 p [[thread_position_in_grid]]) {
        if(p.x>=dst.get_width() || p.y>=dst.get_height()) return;
        float2 sum=0; float peak=0;
        for(int d=-2;d<=2;d++) {
            float3 v=src.read(uint2(clamp(int(p.x)+d,0,int(src.get_width())-1),p.y)).rgb;
            sum+=v.rg; peak=max(peak,v.b);
        }
        dst.write(float4(sum/5.f,peak,0),p);
    }
    float3 verticalMean(texture2d<float, access::read> src,uint2 p) {
        float2 sum=0; float peak=0;
        for(int d=-2;d<=2;d++) {
            float3 v=src.read(uint2(p.x,clamp(int(p.y)+d,0,int(src.get_height())-1))).rgb;
            sum+=v.rg; peak=max(peak,v.b);
        }
        return float3(sum/5.f,peak);
    }
    kernel void guidedCoefficients(texture2d<float, access::read> src [[texture(0)]],
                                   texture2d<float, access::write> dst [[texture(1)]],
                                   uint2 p [[thread_position_in_grid]]) {
        if(p.x>=dst.get_width() || p.y>=dst.get_height()) return;
        float2 moments=verticalMean(src,p).rg;
        float variance=max(0.f,moments.y-moments.x*moments.x);
        float a=variance/(variance+16.f); // epsilon = (4 luma code values)^2.
        dst.write(float4(a,(1.f-a)*moments.x,a,0),p);
    }
    kernel void guidedAverage(texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 p [[thread_position_in_grid]]) {
        if(p.x>=dst.get_width() || p.y>=dst.get_height()) return;
        dst.write(float4(verticalMean(src,p),0),p);
    }
    float tone(float y,float amount) {
        float x=(y-16.f)/80.f;
        return x>0 && x<1 ? y+80.f*amount*2.f*x*(1.f-x)*(1.f-x) : y;
    }
    template<typename T> T rangeWeight(T difference) {
        return select(exp(-difference*difference/12.5f),T(0),abs(difference)>=8.f);
    }
    kernel void chromaRestore(texture2d<float, access::read> s [[texture(0)]],
                              texture2d<float, access::read> g [[texture(1)]],
                              texture2d<float, access::read> tmp [[texture(2)]],
                              texture2d<float, access::write> dst [[texture(3)]],
                              constant float4 &params [[buffer(0)]],uint2 pos [[thread_position_in_grid]]) {
        int2 p=int2(pos); float factor=params.z;
        float gy=g.read(pos).r*factor, m=mask(gy)*(.6f+.4f*params.x);
        float2 original=s.read(pos).rg*factor, value=original;
        if(m>0) {
            float2 center=tmp.read(pos).rg,sum=center*4.f,weights=4.f;
            for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
                if(dx==0 && dy==0) continue;
                uint2 n=inside(s,p+int2(dx,dy));
                float2 v=tmp.read(n).rg;
                float2 weight=rangeWeight(v-center)*((dx!=0 && dy!=0 ? 1.f:2.f)*rangeWeight(g.read(n).r*factor-gy));
                sum+=weight*v; weights+=weight;
            }
            value=original+m*clamp(sum/weights-original,-2.f,2.f);
        }
        // P010 stores its ten significant bits in the high bits of each word.
        dst.write(float4(round(value*params.w)/(params.w*factor),0,0),pos);
    }
    kernel void lumaRestore(texture2d<float, access::read> s [[texture(0)]],
                            texture2d<float, access::read> tmp [[texture(1)]],
                            texture2d<float, access::sample> coefficients [[texture(2)]],
                            texture2d<float, access::write> dst [[texture(3)]],
                            constant float4 &params [[buffer(0)]],uint2 pos [[thread_position_in_grid]]) {
        int2 p=int2(pos); float factor=params.z;
        float original=s.read(pos).r*factor, m=mask(original)*(.6f+.4f*params.x);
        float lifted=tone(original,params.x);
        if(m>0) {
            float center=tmp.read(pos).r,sum=center*4.f,weights=4.f;
            for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
                if(dx==0 && dy==0) continue;
                float v=tmp.read(inside(s,p+int2(dx,dy))).r;
                float weight=rangeWeight(v-center)*(dx!=0 && dy!=0 ? 1.f:2.f);
                sum+=weight*v; weights+=weight;
            }
            float value=original+m*clamp(sum/weights-original,-2.f,2.f);
            constexpr sampler linearSampler(coord::pixel,address::clamp_to_edge,filter::linear);
            float3 ab=coefficients.sample(linearSampler,(float2(pos)+.5f)/4.f).rgb;
            float base=clamp(ab.x*value+ab.y, value-6.f,value+6.f);
            float left=luma(s,p+int2(-1,0),factor), right=luma(s,p+int2(1,0),factor);
            float up=luma(s,p+int2(0,-1),factor), down=luma(s,p+int2(0,1),factor);
            float localRange=max(max(left,right),max(up,down))-min(min(left,right),min(up,down));
            // Narrow lines/texture get their original detail and tone back.
            // Weak broad steps get a smoothed base rather than amplified residual.
            float fine=abs((left+right-up-down)*.5f);
            float protect=max(smoothstep(4.f,12.f,localRange),smoothstep(1.5f,4.f,fine));
            // A faint line has same-sign differences across its narrow axis
            // and continuity along its length. A broad step (one zero side)
            // or checker noise does not meet both conditions.
            float c=original;
            float hRidge=min(abs(c-left),abs(c-right))*step(.0001f,(c-left)*(c-right))
                *(1.f-smoothstep(.5f,1.5f,abs(c-up)+abs(c-down)));
            float vRidge=min(abs(c-up),abs(c-down))*step(.0001f,(c-up)*(c-down))
                *(1.f-smoothstep(.5f,1.5f,abs(c-left)+abs(c-right)));
            protect=max(protect,smoothstep(.5f,2.f,max(hRidge,vRidge)));
            // High-variance windows protect broad object boundaries from halos.
            protect=max(protect,smoothstep(.9f,.98f,ab.z));
            float residual=value-base;
            // Keep at least 40% of tone-mapped weak texture, even where it is ambiguous
            // with compression blocks. Strong residuals retain full detail.
            float detail=.4f+.6f*smoothstep(2.f,6.f,abs(residual));
            float reconstructed=tone(base,params.x)
                +detail*(tone(value,params.x)-tone(base,params.x));
            lifted=mix(lifted,reconstructed,m*(1.f-protect));
        }
        // P010 stores its ten significant bits in the high bits of each word.
        dst.write(float4(round(lifted*params.w)/(params.w*factor)),pos);
    }
    """
}

// Only UIKit/screen presentation is stubbed. StreamSession's TCP parsing and
// VideoDecoder are compiled verbatim from production sources on the Mac.
struct UIScreen { static let main = UIScreen(); let bounds = CGRect(x:0,y:0,width:960,height:540); let scale = 1.0 }
struct UIDevice { static let current = UIDevice(); let name = "Protocol test" }
final class FrameRenderer {
    var onPresented: ((Double) -> Void)?
    var onStages: ((PresentationStages) -> Void)?
    struct TileGeometry { let width: Int; let height: Int; let strips: [(y: Int, height: Int)] }
    func configureTiles(_ geometry: TileGeometry?) {}
    func showTile(_ index: Int, _ image: CVPixelBuffer, receivedNs: UInt64, group: TileGroupTag?) {}
    func stripBroke(_ index: Int) {}
    func takeTileGroupCounts() -> (complete: Int, partial: Int) { (0, 0) }
    private let lock = NSLock()
    private var count = 0
    var images: Int { lock.lock(); defer { lock.unlock() }; return count }
    func show(_ image: CVPixelBuffer, receivedNs: UInt64) {
        precondition(CVPixelBufferGetWidth(image) == 960)
        lock.lock(); count += 1; lock.unlock()
    }
    func clear() {}
}
final class EncodedFrames {
    let lock = NSLock()
    var frames: [(Data,Bool)] = []
}
setbuf(stdout, nil)
let encoded = EncodedFrames()
var encoder: VTCompressionSession?
precondition(VTCompressionSessionCreate(allocator:nil,width:960,height:540,codecType:kCMVideoCodecType_HEVC,
    encoderSpecification:[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:true] as CFDictionary,
    imageBufferAttributes:nil,compressedDataAllocator:nil,outputCallback: { ref,_,status,_,sample in
        precondition(status == noErr)
        let output = Unmanaged<EncodedFrames>.fromOpaque(ref!).takeUnretainedValue()
        let sample = sample!; let format = CMSampleBufferGetFormatDescription(sample)!
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary:false) as? [[CFString:Any]]
        let sync = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var access = Data()
        if sync {
            for i in 0..<3 {
                var p:UnsafePointer<UInt8>?;var n=0;var count=0;var size:Int32=0
                precondition(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format,parameterSetIndex:i,parameterSetPointerOut:&p,parameterSetSizeOut:&n,parameterSetCountOut:&count,nalUnitHeaderLengthOut:&size) == noErr)
                access.append(contentsOf:[0,0,0,1]);access.append(p!,count:n)
            }
        }
        let block=CMSampleBufferGetDataBuffer(sample)!
        var data=Data(count:CMBlockBufferGetDataLength(block))
        _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:$0.count,destination:$0.baseAddress!) }
        var offset=0
        while offset+4 <= data.count {
            let size=data[offset..<offset+4].reduce(0){ ($0<<8)|Int($1) }; offset+=4
            access.append(contentsOf:[0,0,0,1]); access.append(data[offset..<offset+size]); offset+=size
        }
        output.lock.lock();output.frames.append((access,sync));output.lock.unlock()
    },refcon:Unmanaged.passUnretained(encoded).toOpaque(),compressionSessionOut:&encoder) == noErr)
let enc=encoder!
_ = VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_RealTime,value:kCFBooleanTrue)
_ = VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_AllowFrameReordering,value:kCFBooleanFalse)
_ = VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaxKeyFrameInterval,value:120 as CFNumber)
for index in 0..<25 {
    var pb:CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil,960,540,kCVPixelFormatType_32BGRA,[kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&pb) == kCVReturnSuccess)
    CVPixelBufferLockBaseAddress(pb!,[])
    memset(CVPixelBufferGetBaseAddress(pb!),Int32(32+index*5),CVPixelBufferGetBytesPerRow(pb!)*540)
    CVPixelBufferUnlockBaseAddress(pb!,[])
    precondition(VTCompressionSessionEncodeFrame(enc,imageBuffer:pb!,presentationTimeStamp:CMTime(value:Int64(index),timescale:60),duration:CMTime(value:1,timescale:60),frameProperties:nil,sourceFrameRefcon:nil,infoFlagsOut:nil) == noErr)
}
VTCompressionSessionCompleteFrames(enc,untilPresentationTimeStamp:.invalid)
VTCompressionSessionInvalidate(enc)
precondition(encoded.frames.count==25 && encoded.frames[0].1 && !encoded.frames[24].1)
func packet(_ frame:(Data,Bool)) -> Data {
    var p=Data([6]); var size=UInt32(frame.0.count).bigEndian
    withUnsafeBytes(of:&size){p.append(contentsOf:$0)}
    p.append(frame.1 ? 1:0)
    // Deliberately opposite low timestamp bit: catches the former offset-13 bug.
    p.append(contentsOf:[0,0,0,0,0,0,0,frame.1 ? 0:1]);p.append(frame.0)
    precondition(VideoFrameWire.isSync(p)==frame.1)
    var sliced=Data([99]);sliced.append(p);sliced.removeFirst()
    precondition(VideoFrameWire.isSync(sliced)==frame.1)
    return p
}
let listener=try NWListener(using:.tcp,on:.any)
let queue=DispatchQueue(label:"test.mockHost")
let ready=DispatchSemaphore(value:0)
var peer:NWConnection?
listener.stateUpdateHandler={if case .ready=$0 {ready.signal()} }
listener.newConnectionHandler={ conn in
    peer=conn
    conn.stateUpdateHandler={state in
        if case .ready=state {
            conn.receive(minimumIncompleteLength:37,maximumLength:256){ _,_,_,_ in
                var burst=Data("SSWR".utf8);burst.append(0);burst.append(1)
                for value:UInt32 in [960,540,0] {var v=value.bigEndian;withUnsafeBytes(of:&v){burst.append(contentsOf:$0)}}
                for frame in encoded.frames.prefix(24) {burst.append(packet(frame))}
                conn.send(content:burst.prefix(7),completion:.contentProcessed{_ in})
                conn.send(content:burst.dropFirst(7),completion:.contentProcessed{_ in})
            }
        }
    }
    conn.start(queue:queue)
}
listener.start(queue:queue)
precondition(ready.wait(timeout:.now()+3) == .success)
let token=Data(repeating:0x42,count:32).base64EncodedString()
let pairing=PairedMac(qrString:"sidescreen://127.0.0.1:\(listener.port!.rawValue)?t=\(token)")!
let client=StreamSession();client.connect(to:pairing)
func pump(until condition:()->Bool, timeout:Double) -> Bool {
    let until=Date().addingTimeInterval(timeout)
    while !condition() && Date()<until { RunLoop.current.run(until:Date().addingTimeInterval(0.005)) }
    return condition()
}
precondition(pump(until:{client.renderer.images==24},timeout:8),"TCP burst lost reference chain, images=\(client.renderer.images)")
print("PASS actual StreamSession fragmented auth/header + 24-frame TCP burst: all decoded (IDR + dependent P frames)")
RunLoop.current.run(until:Date().addingTimeInterval(1.7))
let start=DispatchTime.now().uptimeNanoseconds
peer!.send(content:packet(encoded.frames[24]),completion:.contentProcessed{_ in})
precondition(pump(until:{client.renderer.images==25},timeout:1))
let elapsed=Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
precondition(elapsed<200,"Unexpected idle wake delay: \(elapsed)ms")
print("PASS idle-to-motion after 1.7s: \(elapsed)ms, warm decoder, no extra IDR required; Mac test, not iPad latency")
peer?.send(content:nil,contentContext:.finalMessage,isComplete:true,completion:.contentProcessed{_ in})
precondition(pump(until:{if case .failed=client.state{return true};return false},timeout:2),"EOF was lost after async parsing")
client.disconnect();peer?.cancel();listener.cancel()
print("PASS EOF after drained burst; metadata flags independent of timestamp and Data slice offset")

// Real UDP socket + production StreamSession/assembler/VT decoder, without a
// display permission or changing the user's active SideScreen sessions.
func extPacket(_ object: [String: Any]) -> Data {
    let body = try! JSONSerialization.data(withJSONObject: object)
    var data = Data([20,83,83,88,49,UInt8(body.count >> 8),UInt8(body.count & 255)])
    data.append(body); return data
}
let udpListener = try NWListener(using:.udp,on:.any)
let udpReady = DispatchSemaphore(value:0)
var udpPeer:NWConnection?
var acknowledge = true
udpListener.stateUpdateHandler = { if case .ready = $0 { udpReady.signal() } }
udpListener.newConnectionHandler = { conn in
    udpPeer = conn
    func receiveHello() {
        conn.receiveMessage { data,_,_,error in
            guard error == nil else { return }
            if data?.prefix(4) == Data("SSU2".utf8), acknowledge {
                conn.send(content:Data("SSA2".utf8),completion:.idempotent)
            }
            receiveHello()
        }
    }
    conn.stateUpdateHandler = { if case .ready = $0 { receiveHello() } }
    conn.start(queue:queue)
}
udpListener.start(queue:queue)
precondition(udpReady.wait(timeout:.now()+2) == .success)
let controlListener = try NWListener(using:.tcp,on:.any)
let controlReady = DispatchSemaphore(value:0)
var controlPeer:NWConnection?
var fallbackSeen = false
var recoverySeen = false
var telemetrySeen = false
controlListener.stateUpdateHandler = { if case .ready = $0 {controlReady.signal()} }
controlListener.newConnectionHandler = { conn in
    controlPeer = conn
    var input = Data()
    func receiveControl() {
        conn.receive(minimumIncompleteLength:1,maximumLength:4096) { data,_,complete,error in
            guard error == nil, !complete else {return}
            if let data {
                input.append(data)
                recoverySeen = recoverySeen || input.range(of:Data([7,1])) != nil
                let text = String(decoding:input,as:UTF8.self)
                telemetrySeen = telemetrySeen || text.contains("assemblyMaxMs")
                if text.contains("\"tcp\"") && !fallbackSeen {
                    fallbackSeen = true
                    conn.send(content:packet(encoded.frames[0]),completion:.idempotent)
                }
            }
            receiveControl()
        }
    }
    conn.stateUpdateHandler = { state in
        if case .ready = state {
            conn.receive(minimumIncompleteLength:37,maximumLength:256) { _,_,_,_ in
                var answer = Data("SSWR".utf8); answer.append(0)
                answer.append(extPacket(["version":1,"kind":"hello","udpVideo":2,"udpPort":Int(udpListener.port!.rawValue),"udpToken":Data(repeating:7,count:32).base64EncodedString()]))
                answer.append(1)
                for value:UInt32 in [960,540,0] {var v=value.bigEndian;withUnsafeBytes(of:&v){answer.append(contentsOf:$0)}}
                conn.send(content:answer,completion:.idempotent)
                receiveControl()
            }
        }
    }
    conn.start(queue:queue)
}
controlListener.start(queue:queue)
precondition(controlReady.wait(timeout:.now()+2) == .success)
let udpClient = StreamSession()
let udpPairing=PairedMac(qrString:"sidescreen://127.0.0.1:\(controlListener.port!.rawValue)?t=\(token)")!
udpClient.connect(to:udpPairing)
precondition(pump(until:{udpPeer != nil},timeout:3),"UDP offer was not negotiated")
func sendUDP(_ frame:(Data,Bool), id:UInt32, omitLast:Bool = false) {
    let count = (frame.0.count + 1199) / 1200
    for index in (0..<count).reversed() where !(omitLast && index == count-1) {
        var p=Data()
        var fid=id.bigEndian;withUnsafeBytes(of:&fid){p.append(contentsOf:$0)}
        var frag=UInt16(index).bigEndian;withUnsafeBytes(of:&frag){p.append(contentsOf:$0)}
        var total=UInt16(count).bigEndian;withUnsafeBytes(of:&total){p.append(contentsOf:$0)}
        p.append(frame.1 ? 1:0);p.append(0)
        p.append(frame.0[(index*1200)..<min(frame.0.count,(index+1)*1200)])
        udpPeer!.send(content:p,completion:.idempotent)
    }
}
sendUDP(encoded.frames[0],id:1)
precondition(pump(until:{udpClient.renderer.images==1},timeout:2),"UDP sync decode failed")
for index in 1..<8 {
    sendUDP(encoded.frames[index],id:UInt32(index+1))
    precondition(pump(until:{udpClient.renderer.images==index+1},timeout:1),"UDP P chain failed")
}
print("PASS UDP reversed fragments: IDR + 7 dependent HEVC P frames decoded")
RunLoop.current.run(until:Date().addingTimeInterval(1.7))
let udpWake=DispatchTime.now().uptimeNanoseconds
sendUDP(encoded.frames[8],id:9)
precondition(pump(until:{udpClient.renderer.images==9},timeout:1))
let udpWakeMs=Double(DispatchTime.now().uptimeNanoseconds-udpWake)/1e6
precondition(udpWakeMs<200)
print("PASS UDP idle-to-motion: \(udpWakeMs)ms, warm decoder and no handshake; Mac harness, not iPad E2E")
// Deliberately omit a whole frame: the next P frame must not be decoded.
sendUDP(encoded.frames[10],id:11)
precondition(pump(until:{recoverySeen},timeout:2),"missing reference did not request recovery")
precondition(udpClient.renderer.images==9,"dependent frame was decoded after loss")
sendUDP(encoded.frames[0],id:12)
precondition(pump(until:{udpClient.renderer.images==10},timeout:2))
precondition(pump(until:{telemetrySeen},timeout:2),"transport feedback missing")
acknowledge=false
precondition(pump(until:{fallbackSeen && udpClient.renderer.images==11},timeout:6),"UDP heartbeat failure did not recover to TCP IDR")
print("PASS UDP loss recovery, transport telemetry, and heartbeat failure → TCP keyframe fallback")
udpClient.disconnect();udpPeer?.cancel();controlPeer?.cancel();udpListener.cancel();controlListener.cancel()

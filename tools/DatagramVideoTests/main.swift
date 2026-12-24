import Foundation
func packet(_ id: UInt32, _ index: UInt16 = 0, _ count: UInt16 = 1, sync: Bool = false, data: Data = Data([42])) -> Data {
    var p = Data()
    for value in [UInt8(id >> 24), UInt8((id >> 16) & 255), UInt8((id >> 8) & 255), UInt8(id & 255), UInt8(index >> 8), UInt8(index & 255), UInt8(count >> 8), UInt8(count & 255), sync ? 1 : 0, 0] { p.append(value) }
    p.append(data); return p
}
let b = DatagramVideoBuffer(); var ids: [UInt32] = []; var losses = 0
b.onFrame = { ids.append($0.id) }; b.onLoss = { losses += 1 }
b.accept(packet(1, sync:true),now:0)
precondition(ids == [1], "complete IDR must not wait for a timer")
b.accept(packet(2,0,2,data:Data(repeating:1,count:1200)),now:1_000_000)
b.accept(packet(3),now:2_000_000)
b.accept(packet(2,1,2),now:3_000_000)
precondition(ids == [1,2,3], "bounded reorder must preserve P references")
b.accept(packet(4,0,2,data:Data(repeating:1,count:1200)),now:4_000_000)
b.expire(now:55_000_000)
precondition(losses == 1 && !b.hasPending, "last missing fragment expires without later traffic")
b.accept(packet(5),now:56_000_000)
precondition(ids == [1,2,3], "do not decode broken dependent frames")
b.accept(packet(6,sync:true),now:57_000_000)
b.accept(packet(7),now:2_000_000_000)
precondition(ids == [1,2,3,6,7], "idle-to-motion P frame delivered immediately")
let stats = b.takeTelemetry()
precondition(stats["missingFragments"] as? Int == 1)
precondition(stats["assemblyMaxMs"] as? Double == 2)
precondition(b.takeTelemetry()["packets"] as? Int == 0)
let wrap = DatagramVideoBuffer(); var wrapped:[UInt32] = []
wrap.onFrame = {wrapped.append($0.id)}
wrap.accept(packet(UInt32.max,sync:true),now:0);wrap.accept(packet(0),now:1)
precondition(wrapped == [UInt32.max,0])
let malformed = DatagramVideoBuffer()
malformed.accept(packet(1,0,2,sync:true),now:0) // short non-final fragment rejected
precondition(!malformed.hasPending)
let recovery = DatagramVideoBuffer(); var recovered:[UInt32] = []
recovery.onFrame = {recovered.append($0.id)}
recovery.accept(packet(1,sync:true),now:0)
recovery.accept(packet(3,sync:true),now:1)
precondition(recovered == [1,3], "complete IDR may skip an entirely missing frame")
print("PASS UDP immediate delivery, reordered references, missing-tail deadline, keyframe recovery, idle P frame, telemetry, malformed bounds, sequence wrap")

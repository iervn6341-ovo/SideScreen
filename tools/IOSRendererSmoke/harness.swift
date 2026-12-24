func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
func buffer() -> CVPixelBuffer {
    var b: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &b) == kCVReturnSuccess)
    return b!
}
let renderer = FrameRenderer()
renderer.configureTiles(.init(width: 16, height: 32, strips: [(0,16),(16,16)]))
drain()
let a = buffer(), b = buffer(), stale = buffer()
renderer.showTile(0, a, receivedNs: 1, group: .init(id: 2, strips: 3))
drain()
precondition(renderer.tiles.allSatisfy { $0 == nil }, "Incomplete group must wait")
renderer.showTile(1, b, receivedNs: 1, group: .init(id: 2, strips: 3))
drain()
precondition(renderer.tiles[0] === a && renderer.tiles[1] === b)
renderer.showTile(0, stale, receivedNs: 1, group: .init(id: 1, strips: 3))
drain()
precondition(renderer.tiles[0] === a, "Late strip must not overwrite a newer frame")
renderer.show(a, receivedNs: 1)
renderer.show(b, receivedNs: 2)
drain()
precondition(renderer.latest === b, "Full frames must coalesce to the newest image")
print("PASS: atomic tile group, stale strip rejection, newest full frame")
// Match UIKit's invalidation API while exercising the renderer on macOS.
extension MTKView { func setNeedsDisplay() { needsDisplay = true } }

// An overloaded render path must coalesce decoded frames rather than queue them.
renderer.configureTiles(nil)
drain()
var notifications = 0
renderer.onFrameReady = { notifications += 1 }
for stamp in 1...10000 { renderer.show(stamp == 10000 ? b : a, receivedNs: UInt64(stamp)) }
precondition(notifications == 0)
drain()
precondition(notifications == 1, "A blocked consumer must receive one latest-frame notification")
precondition(renderer.latest === b)
precondition(renderer.takeUndrawnMarks()?.received == 10000, "Timing must describe the frame actually displayed")
let beforeClear = renderer.latestRevision
renderer.clear()
drain()
precondition(renderer.latest == nil && renderer.latestRevision > beforeClear)
precondition(notifications == 2, "Clearing must notify display so the old image is removed")
print("PASS: 10000-frame burst coalesces, newest timing, clear notification")

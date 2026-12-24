import Foundation
import CoreVideo

/// Opt-in, one-frame capture. Create /tmp/sidescreen-frame-pair.request to
/// capture the exact NV12 input and its timestamp-matched Annex-B output.
/// The next input is forced to IDR so it can be decoded independently.
final class FramePairDiagnostic {
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "com.sidescreen.frame-pair")
    private var pending: UInt64?
    private var lastPoll: UInt64 = 0
    private let root = URL(fileURLWithPath: "/tmp/sidescreen-frame-pair", isDirectory: true)

    func captureInput(_ buffer: CVPixelBuffer, timestamp: UInt64) -> Bool {
        guard timestamp &- lastPoll >= 1_000_000_000 else { return false }
        lastPoll = timestamp
        let trigger = "/tmp/sidescreen-frame-pair.request"
        guard FileManager.default.fileExists(atPath: trigger) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard pending == nil else { return false }
        let tenBit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        guard tenBit || CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) == 2 else {
            debugLog("Frame pair: unsupported input pixel format")
            return false
        }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = width * (tenBit ? 2 : 1)
        var raw = Data(capacity: rowBytes * height * 3 / 2)
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return false }
            let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            for row in 0..<rows {
                raw.append(base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self), count: rowBytes)
            }
        }
        do { try FileManager.default.removeItem(atPath: trigger) }
        catch { debugLog("Frame pair trigger error: \(error)"); return false }
        pending = timestamp
        let directory = root.appendingPathComponent(String(timestamp), isDirectory: true)
        let metadata: [String: Any] = ["timestamp": timestamp, "width": width, "height": height,
            "format": tenBit ? "p010le" : "nv12", "range": "limited", "matrix": "bt709",
            "attachments": String(describing: CVBufferCopyAttachments(buffer, .shouldPropagate))]
        writer.async {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try raw.write(to: directory.appendingPathComponent(tenBit ? "before.p010" : "before.nv12"), options: .atomic)
                try JSONSerialization.data(withJSONObject: metadata, options: .prettyPrinted)
                    .write(to: directory.appendingPathComponent("metadata.json"), options: .atomic)
            } catch { debugLog("Frame pair input write failed: \(error)") }
        }
        debugLog("Frame pair input captured: \(timestamp)")
        return true
    }

    func captureOutput(_ data: Data, timestamp: UInt64, isKeyframe: Bool) {
        lock.lock()
        guard pending == timestamp else { lock.unlock(); return }
        pending = nil
        lock.unlock()
        let directory = root.appendingPathComponent(String(timestamp), isDirectory: true)
        writer.async {
            do {
                guard isKeyframe else { debugLog("Frame pair output was not a keyframe"); return }
                try data.write(to: directory.appendingPathComponent("after.annexb"), options: .atomic)
                debugLog("Frame pair complete: \(directory.path)")
            } catch { debugLog("Frame pair output write failed: \(error)") }
        }
    }

    func cancel(timestamp: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if pending == timestamp { pending = nil }
    }
}

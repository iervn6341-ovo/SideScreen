import Foundation
import ScreenCaptureKit
import CoreImage

/// A paused-scene comparison of the capture API's RGB and YUV output paths.
final class CaptureColorDiagnostic {
    private var lastPoll: UInt64 = 0
    private var busy = false
    private let lock = NSLock()

    func poll(display: SCDisplay, width: Int, height: Int) {
        guard #available(macOS 14.0, *) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard !busy, now &- lastPoll > 1_000_000_000 else { lock.unlock(); return }
        lastPoll = now
        let trigger = "/tmp/sidescreen-color-probe.request"
        guard FileManager.default.fileExists(atPath: trigger) else { lock.unlock(); return }
        do { try FileManager.default.removeItem(atPath: trigger) }
        catch { lock.unlock(); return }
        busy = true
        lock.unlock()
        Task {
            do { try await self.capture(display: display, width: width, height: height, id: now) }
            catch { debugLog("Color probe failed: \(error)") }
            self.finish()
        }
    }

    private func finish() { lock.lock(); busy = false; lock.unlock() }

    @available(macOS 14.0, *)
    private func capture(display: SCDisplay, width: Int, height: Int, id: UInt64) async throws {
        let root = URL(fileURLWithPath: "/tmp/sidescreen-color-probe/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let variants: [(String, OSType, CFString)] = [
            ("rgb-srgb", kCVPixelFormatType_32BGRA, CGColorSpace.sRGB),
            ("rgb-709", kCVPixelFormatType_32BGRA, CGColorSpace.itur_709),
            ("yuv-709", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, CGColorSpace.itur_709),
            ("yuv-srgb", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, CGColorSpace.sRGB)
        ]
        let context = CIContext()
        for (name, format, space) in variants {
            let config = SCStreamConfiguration()
            config.width = width; config.height = height
            config.pixelFormat = format
            config.colorSpaceName = space
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.showsCursor = false
            let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let image = CIImage(cvPixelBuffer: buffer)
            try context.writePNGRepresentation(of: image, to: root.appendingPathComponent(name + "-managed.png"),
                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            try dump(buffer, to: root.appendingPathComponent(name + (format == kCVPixelFormatType_32BGRA ? ".bgra" : ".nv12")))
            let attachments = String(describing: CVBufferCopyAttachments(buffer, .shouldPropagate))
            try attachments.write(to: root.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
        try "\(width)x\(height)".write(to: root.appendingPathComponent("size.txt"), atomically: true, encoding: .utf8)
        debugLog("Color probe complete: \(root.path)")
    }

    private func dump(_ buffer: CVPixelBuffer, to url: URL) throws {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var data = Data()
        let width = CVPixelBufferGetWidth(buffer)
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
                for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    data.append(base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
                        .assumingMemoryBound(to: UInt8.self), count: width)
                }
            }
        } else {
            let base = CVPixelBufferGetBaseAddress(buffer)!
            for row in 0..<CVPixelBufferGetHeight(buffer) {
                data.append(base.advanced(by: row * CVPixelBufferGetBytesPerRow(buffer))
                    .assumingMemoryBound(to: UInt8.self), count: width * 4)
            }
        }
        try data.write(to: url, options: .atomic)
    }
}

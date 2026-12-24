import SwiftUI
import AppKit
import CoreGraphics
import ScreenCaptureKit
import CoreMedia

// Only required by the shared VirtualDisplayManager; no SideScreen services link in.
func debugLog(_ message: String) { print(message) }

@MainActor
final class DisplayModel: ObservableObject {
    @Published var status = "尚未建立虛擬桌面"
    @Published var running = false
    @Published var busy = false
    @Published var error: String?
    private var displays: [VirtualDisplayManager] = []
    @Published var phase = "尚未開始對照"
    @Published var testing = false
    private var testTask: Task<Void, Never>?
    private var streams: [SCStream] = []
    private let sink = CaptureSink()

    func runComparison() {
        guard running, !testing else { return }
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            error = "請先允許「擷取原因對照」的螢幕錄製權限，再重新開啟 App。"
            return
        }
        testing = true
        testTask = Task { @MainActor in
            let cases: [(String, Int, Int, OSType, Int)] = [
                ("A 無擷取", 0, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8),
                ("B 雙桌面 NV12・120 fps・緩衝 8", 2, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8),
                ("C 雙桌面 BGRA・120 fps・緩衝 8", 2, 120, kCVPixelFormatType_32BGRA, 8),
                ("D 雙桌面 NV12・60 fps・緩衝 8", 2, 60, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8),
                ("E 雙桌面 NV12・120 fps・緩衝 3", 2, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 3),
                ("F 只擷取桌面 1・NV12・120 fps・緩衝 8", 1, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8)
            ]
            do {
                for (label, count, fps, format, depth) in cases {
                    try Task.checkCancellation()
                    await stopCapture()
                    phase = label + "（準備）"
                    if count > 0 {
                        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                        try Task.checkCancellation()
                        for manager in displays.prefix(count) {
                            guard let id = manager.displayID,
                                  let display = content.displays.first(where: { $0.displayID == id }) else {
                                throw VirtualDisplayError.displayNotCreated
                            }
                            let config = SCStreamConfiguration()
                            config.width = Int(CGDisplayPixelsWide(id)); config.height = Int(CGDisplayPixelsHigh(id))
                            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
                            config.pixelFormat = format
                            config.colorSpaceName = CGColorSpace.sRGB
                            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
                            config.queueDepth = depth
                            config.showsCursor = true; config.capturesAudio = false
                            config.backgroundColor = .clear; config.scalesToFit = false
                            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: sink)
                            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "lab.capture.\(id)", qos: .userInteractive))
                            streams.append(stream)
                            try await stream.startCapture()
                        }
                    }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    phase = label
                    sink.mark("BEGIN " + label)
                    for remaining in stride(from: 20, through: 1, by: -1) {
                        phase = label + " · \(remaining) 秒"
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                        if let captureError = sink.failure() {
                            throw NSError(domain: "CaptureIsolation", code: 1, userInfo: [NSLocalizedDescriptionKey: captureError])
                        }
                        sink.report(label)
                    }
                    sink.mark("END " + label)
                }
                phase = "六組對照完成，已停止擷取"
            } catch {
                phase = "對照停止"
                if !(error is CancellationError) { self.error = error.localizedDescription }
                sink.mark("STOP " + error.localizedDescription)
            }
            await stopCapture()
            testing = false
            testTask = nil
        }
    }
    func cancelComparison() { testTask?.cancel() }
    private func stopCapture() async {
        for stream in streams { try? await stream.stopCapture() }
        streams.removeAll()
        sink.reset()
    }


    func create() {
        guard !running, !busy else { return }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.sidescreen.app").contains(where: { !$0.isTerminated }) else {
            error = "請先結束 SideScreen，避免重複建立相同的虛擬顯示器。"
            return
        }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                for (index, size) in [(1920, 1200), (1600, 1200)].enumerated() {
                    let manager = VirtualDisplayManager(slot: index)
                    displays.append(manager)
                    try manager.createDisplay(width: size.0, height: size.1, refreshRate: 120,
                                              hiDPI: false, name: index == 0 ? "SideScreen" : "SideScreen 2")
                    // Match SideScreen: an already extended display can reject this operation.
                    try? manager.disableMirrorMode()
                }
                try await Task.sleep(nanoseconds: 500_000_000)
                guard displays.allSatisfy({ $0.verifyDisplayRegistered() && $0.displayID.map { CGDisplayIsInMirrorSet($0) == 0 } == true }) else {
                    throw VirtualDisplayError.creationFailed("系統未確認兩個顯示器上線")
                }
                running = true
                status = "兩個虛擬桌面已建立 · 120 Hz"
            } catch {
                remove()
                self.error = error.localizedDescription
            }
        }
    }

    func remove() {
        for display in displays { display.destroyDisplay() }
        displays.removeAll()
        running = false
        status = "尚未建立虛擬桌面"
    }
}

@main
struct CaptureIsolationLabApp: App {
    @StateObject private var model = DisplayModel()
    var body: some Scene {
        WindowGroup("擷取原因對照") {
            VStack(alignment: .leading, spacing: 20) {
                Label("擷取原因對照", systemImage: "display.2")
                    .font(.title2.bold())
                Text("固定兩個延伸螢幕，逐項比較擷取設定；不編碼、不傳送。")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 8) {
                    Text("桌面 1　1920 × 1200 · 120 Hz")
                    Text("桌面 2　1600 × 1200 · 120 Hz")
                    Text("HiDPI 關閉 · 與 SideScreen 使用相同建立程式")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Label(model.status, systemImage: model.running ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(model.running ? .green : .secondary)
                Text(model.phase).font(.headline)
                HStack {
                    Button("開始六組對照（約 2 分鐘）") { model.runComparison() }
                        .disabled(!model.running || model.testing || model.busy)
                    Button("停止對照") { model.cancelComparison() }.disabled(!model.testing)
                }
                HStack {
                    Button("建立兩個桌面") { model.create() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.running || model.busy)
                    Button("移除桌面") { model.remove() }
                        .disabled(!model.running || model.busy || model.testing)
                    Spacer()
                    Button("結束") { model.remove(); NSApplication.shared.terminate(nil) }
                        .disabled(model.busy || model.testing)
                }
                Text("每組 20 秒。持續開關 Mission Control，留意哪一組比較順。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(28).frame(width: 600)
            .alert("無法建立桌面", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                Button("好") { model.error = nil }
            } message: { Text(model.error ?? "") }
        }
        .windowResizability(.contentSize)
    }
}


final class CaptureSink: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var callbacks = 0
    private var complete = 0
    private var streamError: String?
    private let file: FileHandle? = {
        let path = "/tmp/sidescreen-capture-isolation.log"
        FileManager.default.createFile(atPath: path, contents: nil)
        let f = FileHandle(forWritingAtPath: path); f?.seekToEndOfFile(); return f
    }()
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let isComplete = (attachments?.first?[.status] as? Int) == SCFrameStatus.complete.rawValue
        lock.lock(); callbacks += 1; if isComplete { complete += 1 }; lock.unlock()
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock(); streamError = error.localizedDescription; lock.unlock()
        mark("STREAM_ERROR " + error.localizedDescription)
    }
    func failure() -> String? { lock.lock(); defer { lock.unlock() }; return streamError }
    func reset() { lock.lock(); callbacks = 0; complete = 0; streamError = nil; lock.unlock() }
    func report(_ phase: String) {
        lock.lock(); let c = callbacks, f = complete; callbacks = 0; complete = 0; lock.unlock()
        mark("SAMPLE \(phase) callbacks=\(c) complete=\(f)")
    }
    func mark(_ text: String) {
        let line = "\(Date().timeIntervalSince1970) \(text)\n"
        lock.lock(); if let data = line.data(using: .utf8) { file?.write(data) }; lock.unlock()
    }
}

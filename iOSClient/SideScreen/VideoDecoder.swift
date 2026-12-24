import CoreImage
import CoreMedia
import MetalKit
import VideoToolbox
import SwiftUI

enum VideoFrameWire {
    // type(1), size(4), flags(1), timestamp(8). Never read timestamp as flags.
    static func isSync(_ header: Data) -> Bool {
        guard header.count >= 14, header.first == 6 else { return false }
        return header[header.index(header.startIndex, offsetBy: 5)] & 1 != 0
    }
}

/// The strips of one captured frame (Mac "tileSync"): the id and a bit per strip.
struct TileGroupTag: Equatable {
    static let wireSize = 5
    let id: UInt32
    let strips: UInt8

    init(id: UInt32, strips: UInt8) { self.id = id; self.strips = strips }

    init?(prefixOf data: Data) {
        guard data.count > Self.wireSize else { return nil }
        let bytes = data.prefix(Self.wireSize)
        id = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        strips = bytes[bytes.startIndex + 4]
    }

    /// Carried through VideoToolbox's frame refcon; 0 means no group.
    init?(rawValue: UInt64) {
        guard rawValue != 0 else { return nil }
        id = UInt32(truncatingIfNeeded: rawValue >> 8)
        strips = UInt8(truncatingIfNeeded: rawValue)
    }

    var rawValue: UInt64 { UInt64(id) << 8 | UInt64(strips) }
}

/// The Mac sends Annex B access units. VideoToolbox expects length-prefixed NAL units.
final class VideoDecoder {
    enum Codec { case hevc, h264 }

    var onRecoveryNeeded: (() -> Void)?
    var onDecodeTiming: ((Double, Int) -> Void)?
    private let admissionLock = NSLock()
    private var pendingFrames = 0
    private var admissionEpoch = 0
    private var waitingForSync = true
    /// Access units allowed to queue before the chain is dropped for an IDR.
    /// AWDL hands over a stalled strip's frames in a burst; at ~1.5 ms a
    /// decode, eight drain in ~12 ms, while dropping them costs a keyframe
    /// and a torn picture until it lands.
    static let maxPendingFrames = 8
    /// Why recovery was asked for since the last read (under admissionLock).
    private var overflowRecoveries = 0
    private var decodeErrorRecoveries = 0
    /// The image, when its access unit reached `decode` (uptime nanoseconds), and its `decode` tag.
    var onImage: ((CVPixelBuffer, UInt64, UInt64) -> Void)?
    private let queue = DispatchQueue(label: "com.sidescreen.ios.decoder", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private var codec: Codec = .hevc
    private var parameterSets: [Int: Data] = [:]
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    deinit {
        // VT retains native decoding resources until explicitly invalidated.
        resetSession()
    }

    func setCodec(_ codec: Codec) {
        invalidateAdmission()
        queue.async {
            self.codec = codec
            self.parameterSets.removeAll()
            self.resetSession()
        }
    }

    func decode(_ accessUnit: Data, isSync: Bool, tag: UInt64 = 0, completion: @escaping () -> Void = {}) {
        let received = DispatchTime.now().uptimeNanoseconds
        admissionLock.lock()
        if pendingFrames >= Self.maxPendingFrames {
            overflowRecoveries += 1
            admissionEpoch += 1
            waitingForSync = true
            admissionLock.unlock()
            onRecoveryNeeded?()
            completion()
            return
        }
        if waitingForSync && !isSync {
            admissionLock.unlock()
            onRecoveryNeeded?()
            completion()
            return
        }
        if isSync { waitingForSync = false }
        let epoch = admissionEpoch
        pendingFrames += 1
        admissionLock.unlock()
        queue.async {
            defer {
                self.admissionLock.lock(); self.pendingFrames -= 1; self.admissionLock.unlock()
                completion()
            }
            self.admissionLock.lock()
            let valid = self.admissionEpoch == epoch
            self.admissionLock.unlock()
            guard valid else { return }
            autoreleasepool {
                self.decodeOnQueue(accessUnit, received: received, tag: tag)
            }
        }
    }

    func discardUntilSync() { invalidateAdmission() }

    /// Still dropping access units until an IDR. Any thread.
    var needsSync: Bool {
        admissionLock.lock(); defer { admissionLock.unlock() }
        return waitingForSync
    }

    func takeRecoveryCounts() -> (overflow: Int, decodeError: Int) {
        admissionLock.lock(); defer { admissionLock.unlock() }
        defer { overflowRecoveries = 0; decodeErrorRecoveries = 0 }
        return (overflowRecoveries, decodeErrorRecoveries)
    }

    private func noteDecodeError() {
        admissionLock.lock(); decodeErrorRecoveries += 1; admissionLock.unlock()
    }

    private func invalidateAdmission() {
        admissionLock.lock()
        admissionEpoch += 1
        waitingForSync = true
        admissionLock.unlock()
    }

    func reset() {
        invalidateAdmission()
        queue.async {
            self.parameterSets.removeAll()
            self.resetSession()
        }
    }

    private func resetSession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
    }

    private func decodeOnQueue(_ data: Data, received: UInt64, tag: UInt64) {
        let bytes = [UInt8](data)
        var units: [Data] = []
        var starts: [(Int, Int)] = []
        var i = 0
        while i + 3 < bytes.count {
            if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                starts.append((i, 3)); i += 3
            } else if i + 4 < bytes.count && bytes[i] == 0 && bytes[i + 1] == 0 &&
                        bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                starts.append((i, 4)); i += 4
            } else { i += 1 }
        }
        for index in starts.indices {
            let begin = starts[index].0 + starts[index].1
            let end = index + 1 < starts.count ? starts[index + 1].0 : bytes.count
            if end > begin { units.append(Data(bytes[begin..<end])) }
        }
        guard !units.isEmpty else { return }

        var changed = false
        var packed = Data()
        for unit in units {
            guard let first = unit.first else { continue }
            let type = codec == .hevc ? Int((first >> 1) & 0x3f) : Int(first & 0x1f)
            let isParameter = codec == .hevc ? (type == 32 || type == 33 || type == 34)
                                              : (type == 7 || type == 8)
            if isParameter {
                if parameterSets[type] != unit { parameterSets[type] = unit; changed = true }
            } else {
                var size = UInt32(unit.count).bigEndian
                withUnsafeBytes(of: &size) { packed.append(contentsOf: $0) }
                packed.append(unit)
            }
        }
        if changed { resetSession() }
        if session == nil { createSession() }
        guard let session, let format, !packed.isEmpty else { return }

        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: packed.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: packed.count, flags: 0, blockBufferOut: &block)
        guard blockStatus == noErr, let block else { return }
        let copyStatus = packed.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: packed.count)
        }
        guard copyStatus == noErr else { return }

        var sample: CMSampleBuffer?
        var sampleSize = packed.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(received / 1000), timescale: 1_000_000), decodeTimeStamp: .invalid)
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample)
        guard sampleStatus == noErr, let sample else { return }
        var info = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                          flags: [], frameRefcon: UnsafeMutableRawPointer(bitPattern: UInt(tag)),
                                          infoFlagsOut: &info)
        if status != noErr { noteDecodeError(); invalidateAdmission(); onRecoveryNeeded?() }
    }

    private func createSession() {
        let types = codec == .hevc ? [32, 33, 34] : [7, 8]
        guard types.allSatisfy({ parameterSets[$0] != nil }) else { return }
        let sets = types.compactMap { parameterSets[$0] as NSData? }
        var pointers = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        var sizes = sets.map { $0.length }
        var newFormat: CMFormatDescription?
        let status: OSStatus = pointers.withUnsafeMutableBufferPointer { pointerBuffer in
            sizes.withUnsafeMutableBufferPointer { sizeBuffer in
                if codec == .hevc {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!, nalUnitHeaderLength: 4,
                        extensions: nil, formatDescriptionOut: &newFormat)
                }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: pointerBuffer.baseAddress!,
                    parameterSetSizes: sizeBuffer.baseAddress!, nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat)
            }
        }
        guard status == noErr, let newFormat else { return }
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, frameRefCon, status, _, imageBuffer, pts, _ in
                guard let refCon else { return }
                let decoder = Unmanaged<VideoDecoder>.fromOpaque(refCon).takeUnretainedValue()
                guard status == noErr, let imageBuffer else {
                    decoder.noteDecodeError()
                    decoder.invalidateAdmission()
                    decoder.onRecoveryNeeded?()
                    return
                }
                if pts.isValid {
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds) / 1e6 - pts.seconds * 1000
                    if elapsed >= 0 && elapsed < 60000 {
                        decoder.admissionLock.lock()
                        let pending = max(0, decoder.pendingFrames - 1)
                        decoder.admissionLock.unlock()
                        decoder.onDecodeTiming?(elapsed, pending)
                    }
                }
                decoder.onImage?(imageBuffer, pts.isValid ? UInt64(max(0, pts.value)) * 1000 : DispatchTime.now().uptimeNanoseconds,
                                 UInt64(UInt(bitPattern: frameRefCon)))
            }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        var newSession: VTDecompressionSession?
        let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         kCVPixelBufferMetalCompatibilityKey as String: true]
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: newFormat,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callback, decompressionSessionOut: &newSession)
        guard sessionStatus == noErr else { return }
        if let newSession {
            VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        format = newFormat
        session = newSession
    }
}

/// Where one presented update spent its time, in milliseconds on this device's
/// clock, from the complete access unit reaching the decoder to the display.
struct PresentationStages {
    let decode: Double
    let gate: Double
    let mainQueue: Double
    let drawWait: Double
    let drawable: Double
    let render: Double
    let present: Double
    var total: Double { decode + gate + mainQueue + drawWait + drawable + render + present }
}

final class FrameRenderer {
    /// Uptime nanoseconds at each step of one update's way to the display.
    struct DrawMarks {
        let received: UInt64
        let decoded: UInt64
        let committed: UInt64
        let applied: UInt64
        var drawStart: UInt64 = 0
        var drawableReady: UInt64 = 0
        var presentCall: UInt64 = 0
    }

    /// Strips of a captured frame that have decoded so far.
    private struct OpenTileGroup {
        let expected: UInt8
        var arrived: UInt8 = 0
        var buffers: [Int: CVPixelBuffer] = [:]
        let received: UInt64
        let decoded: UInt64
    }

    /// Safety net only. A frame waits for every strip it was encoded with,
    /// however slow: under full-screen motion the Mac's strips finished
    /// 31-69 ms apart, and any shorter wait drew a quarter of frames from two
    /// captures at once — the tearing Sidecar never shows (2026-11-08). A
    /// strip that is really lost is reported through `stripBroke` (UDP
    /// deadline or decoder error) and stops being waited for at once; this
    /// only covers a strip that silently never comes.
    private static let tileGroupTimeout: TimeInterval = 0.25

    /// Main-thread notification; decoded frames remain a latest-only mailbox.
    var onFrameReady: (() -> Void)?
    var onPresented: ((Double) -> Void)?
    var onStages: ((PresentationStages) -> Void)?
    private var pendingMarks: (received: UInt64, decoded: UInt64, committed: UInt64)? // under lock
    private var openTileGroups: [UInt32: OpenTileGroup] = [:] // under lock
    private var committedTileGroup: UInt32 = 0 // under lock
    private var brokenStrips: UInt8 = 0 // under lock
    private var completeTileGroups = 0 // under lock
    private var partialTileGroups = 0 // under lock
    private var undrawnMarks: DrawMarks? // main thread
    private(set) var latestRevision: UInt64 = 0
    private var nextRevision: UInt64 = 0
    private var presentedRevision: UInt64 = 0
    weak var view: MTKView?
    var latest: CVPixelBuffer?
    private let lock = NSLock()
    private var pending: CVPixelBuffer?
    private var scheduled = false

    // Tile mode (main thread): strips of one frame, each from its own decoder.
    struct TileGeometry { let width: Int; let height: Int; let strips: [(y: Int, height: Int)] }
    private(set) var tileGeometry: TileGeometry?
    private(set) var tiles: [CVPixelBuffer?] = []
    private var pendingTiles: [Int: CVPixelBuffer] = [:]

    func configureTiles(_ geometry: TileGeometry?) {
        lock.lock(); pendingTiles.removeAll(); resetTileGroupsLocked(); lock.unlock()
        DispatchQueue.main.async {
            self.tileGeometry = geometry
            self.tiles = Array(repeating: nil, count: geometry?.strips.count ?? 0)
            self.view?.setNeedsDisplay()
        }
    }

    /// A decoded strip; unchanged strips keep their last image. A strip with a
    /// group waits for the rest of its frame, so one draw never mixes two
    /// frames across a seam, which looks like tearing on anything moving.
    func showTile(_ index: Int, _ pixelBuffer: CVPixelBuffer, receivedNs: UInt64, group: TileGroupTag?) {
        let decoded = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        brokenStrips &= ~(UInt8(1) << UInt8(index))
        if let group, group.id <= committedTileGroup {
            lock.unlock()
            return // Never roll a displayed strip back to an older capture.
        }
        guard let group else {
            // No group from this Mac, or its frame already went without it.
            if group != nil { partialTileGroups += 1 }
            nextRevision &+= 1
            pendingTiles[index] = pixelBuffer
            if pendingMarks == nil { pendingMarks = (receivedNs, decoded, decoded) }
            let enqueue = !scheduled
            scheduled = true
            lock.unlock()
            if enqueue { DispatchQueue.main.async { self.applyPending() } }
            return
        }
        let isNew = openTileGroups[group.id] == nil
        var open = openTileGroups[group.id]
            ?? OpenTileGroup(expected: group.strips, received: receivedNs, decoded: decoded)
        open.arrived |= UInt8(1) << UInt8(index)
        open.buffers[index] = pixelBuffer
        openTileGroups[group.id] = open
        let enqueue = commitReadyTileGroupsLocked()
        lock.unlock()
        if enqueue { DispatchQueue.main.async { self.applyPending() } }
        guard isNew else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tileGroupTimeout) { self.expireTileGroup(group.id) }
    }

    /// The strip lost its reference chain and sends nothing until its IDR:
    /// frames stop waiting for it.
    func stripBroke(_ index: Int) {
        lock.lock()
        brokenStrips |= UInt8(1) << UInt8(index)
        let enqueue = commitReadyTileGroupsLocked()
        lock.unlock()
        if enqueue { DispatchQueue.main.async { self.applyPending() } }
    }

    func takeTileGroupCounts() -> (complete: Int, partial: Int) {
        lock.lock(); defer { lock.unlock() }
        defer { completeTileGroups = 0; partialTileGroups = 0 }
        return (completeTileGroups, partialTileGroups)
    }

    /// Main thread.
    private func expireTileGroup(_ id: UInt32) {
        lock.lock()
        let enqueue = id > committedTileGroup && commitTileGroupsLocked(through: id)
        lock.unlock()
        if enqueue { applyPending() }
    }

    /// Returns whether the caller must schedule `applyPending`.
    /// In order: a ready frame waits behind an older one still missing a
    /// strip, since strips come from separate encoders and an older frame's
    /// strip can land after a newer frame's. Committing past it would leave
    /// that strip a frame behind its neighbours.
    private func commitReadyTileGroupsLocked() -> Bool {
        var through: UInt32?
        for key in openTileGroups.keys.sorted() {
            guard let open = openTileGroups[key], open.expected & ~brokenStrips & ~open.arrived == 0 else { break }
            through = key
        }
        guard let through else { return false }
        return commitTileGroupsLocked(through: through)
    }

    /// Hands over `id` and any older frame together, oldest first, as one update.
    private func commitTileGroupsLocked(through id: UInt32) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        for key in openTileGroups.keys.filter({ $0 <= id }).sorted() {
            guard let open = openTileGroups.removeValue(forKey: key) else { continue }
            if open.arrived == open.expected { completeTileGroups += 1 } else { partialTileGroups += 1 }
            pendingTiles.merge(open.buffers) { $1 }
            if pendingMarks == nil { pendingMarks = (open.received, open.decoded, now) }
        }
        committedTileGroup = id
        nextRevision &+= 1
        let enqueue = !scheduled
        scheduled = true
        return enqueue
    }

    private func resetTileGroupsLocked() {
        openTileGroups.removeAll()
        committedTileGroup = 0
        brokenStrips = 0
    }

    private func applyPending() {
        lock.lock()
        let newest = pending, newTiles = pendingTiles, revision = nextRevision, marks = pendingMarks
        pending = nil; pendingTiles.removeAll(); scheduled = false; pendingMarks = nil
        lock.unlock()
        // Full frames replace both pixels and timing; do not attribute a newer
        // displayed image to an older image that was intentionally skipped.
        if let marks, newest != nil || undrawnMarks == nil {
            undrawnMarks = DrawMarks(received: marks.received, decoded: marks.decoded, committed: marks.committed,
                                     applied: DispatchTime.now().uptimeNanoseconds)
        }
        if let newest { latest = newest }
        for (index, buffer) in newTiles where tiles.indices.contains(index) { tiles[index] = buffer }
        guard newest != nil || !newTiles.isEmpty else { return }
        latestRevision = revision
        onFrameReady?()
        view?.setNeedsDisplay()
    }

    /// Main thread. The full frame, or the strips composited in frame space
    /// (Core Image's origin is bottom-left, strips are top-down).
    func currentImage() -> CIImage? {
        guard let geometry = tileGeometry else { return latest.map { CIImage(cvPixelBuffer: $0) } }
        guard tiles.contains(where: { $0 != nil }) else { return nil }
        let frame = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height)
        var image = CIImage(color: .black).cropped(to: frame)
        var strips: CIImage?
        for (index, buffer) in tiles.enumerated() {
            guard let buffer, geometry.strips.indices.contains(index) else { continue }
            let strip = geometry.strips[index]
            let height = CGFloat(strip.height)
            // Strip heights need not be a multiple of the coded block size, so
            // the decoded buffer may carry padding rows below the picture
            // (low y in Core Image). Keep exactly the strip's own rows.
            let decoded = CIImage(cvPixelBuffer: buffer)
            let picture = decoded.cropped(to: CGRect(x: 0, y: decoded.extent.height - height,
                                                     width: CGFloat(geometry.width), height: height))
            let target = CGRect(x: 0, y: CGFloat(geometry.height - strip.y - strip.height),
                                width: CGFloat(geometry.width), height: height)
            // Scaling to the view samples across strip edges; extend each
            // strip's edge rows a little so neighbours overlap instead of
            // blending with the black base (a visible line at the seam). The
            // extensions stay underneath: on top they would replace a
            // neighbour's real rows.
            let placed = picture.transformed(by: CGAffineTransform(translationX: 0, y: target.minY - picture.extent.minY))
            image = placed.clampedToExtent()
                .cropped(to: target.insetBy(dx: 0, dy: -2))
                .composited(over: image)
            strips = strips.map { placed.composited(over: $0) } ?? placed
        }
        return (strips?.composited(over: image) ?? image).cropped(to: frame)
    }

    func show(_ pixelBuffer: CVPixelBuffer, receivedNs: UInt64) {
        let decoded = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        nextRevision &+= 1
        pending = pixelBuffer // decoded frames are safe to replace
        pendingMarks = (receivedNs, decoded, decoded)
        let enqueue = !scheduled
        scheduled = true
        lock.unlock()
        guard enqueue else { return }
        DispatchQueue.main.async { self.applyPending() }
    }

    /// Main thread: the marks of the updates this draw is about to show.
    func takeUndrawnMarks() -> DrawMarks? {
        defer { undrawnMarks = nil }
        return undrawnMarks
    }

    func recordPresentation(revision: UInt64, time: Double, marks: DrawMarks?) {
        lock.lock()
        guard revision > presentedRevision, time > 0 else { lock.unlock(); return }
        presentedRevision = revision
        lock.unlock()
        onPresented?(time * 1000)
        guard let marks else { return }
        // `time` is on the media clock; express it on the uptime clock of the marks.
        let sincePresented = max(0, CACurrentMediaTime() - time)
        let presented = DispatchTime.now().uptimeNanoseconds &- UInt64(sincePresented * 1e9)
        func ms(_ from: UInt64, _ to: UInt64) -> Double { to > from ? Double(to - from) / 1e6 : 0 }
        onStages?(PresentationStages(
            decode: ms(marks.received, marks.decoded),
            gate: ms(marks.decoded, marks.committed),
            mainQueue: ms(marks.committed, marks.applied),
            drawWait: ms(marks.applied, marks.drawStart),
            drawable: ms(marks.drawStart, marks.drawableReady),
            render: ms(marks.drawableReady, marks.presentCall),
            present: ms(marks.presentCall, presented)))
    }

    func clear() {
        lock.lock(); pending = nil; pendingTiles.removeAll(); pendingMarks = nil; nextRevision &+= 1; presentedRevision = nextRevision; resetTileGroupsLocked(); lock.unlock()
        DispatchQueue.main.async {
            self.undrawnMarks = nil
            self.latest = nil
            self.latestRevision &+= 1
            self.tiles = Array(repeating: nil, count: self.tiles.count)
            self.onFrameReady?()
            self.view?.setNeedsDisplay()
        }
    }
}

struct VideoSurface: UIViewRepresentable {
    let renderer: FrameRenderer

    func makeCoordinator() -> Coordinator { Coordinator(renderer: renderer) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = UIScreen.main.maximumFramesPerSecond
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        // One drawable may be scanned out while two bounded submissions overlap.
        // The submission gate, rather than drawable starvation, limits work.
        (view.layer as? CAMetalLayer)?.maximumDrawableCount = 3
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = context.coordinator
        renderer.view = view
        context.coordinator.view = view
        renderer.onFrameReady = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.draw(in: view)
        }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.delegate = nil
        coordinator.view = nil
        if coordinator.renderer.view === uiView {
            coordinator.renderer.onFrameReady = nil
            coordinator.renderer.view = nil
        }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let renderer: FrameRenderer
        let context: CIContext
        private let commandQueue: MTLCommandQueue
        private let inFlight = DispatchSemaphore(value: 2)
        weak var view: MTKView?
        private let renderQueue = DispatchQueue(label: "com.sidescreen.ios.render", qos: .userInteractive)
        private var submittedRevision: UInt64 = .max
        private var submittedSize: CGSize = .zero

        init(renderer: FrameRenderer) {
            self.renderer = renderer
            let device = MTLCreateSystemDefaultDevice()!
            self.context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
            self.commandQueue = device.makeCommandQueue()!
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard view.window != nil, view.drawableSize.width > 0, view.drawableSize.height > 0 else { return }
            guard renderer.latestRevision != submittedRevision || view.drawableSize != submittedSize else { return }
            guard inFlight.wait(timeout: .now()) == .success else { return }
            // Snapshot UIKit/renderer state on main; never wait for a drawable here.
            guard let layer = view.layer as? CAMetalLayer else {
                inFlight.signal()
                return
            }
            let size = view.drawableSize
            let image = renderer.currentImage() ?? CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
            let revision = renderer.latestRevision
            let pendingMarks = renderer.takeUndrawnMarks()
            submittedRevision = revision
            submittedSize = size
            renderQueue.async { [self] in
                autoreleasepool {
                    render(image, layer: layer, size: size, revision: revision, marks: pendingMarks)
                }
            }
        }

        private func render(_ image: CIImage, layer: CAMetalLayer, size: CGSize,
                            revision: UInt64, marks pendingMarks: FrameRenderer.DrawMarks?) {
            var committed = false
            defer {
                if !committed {
                    inFlight.signal()
                    DispatchQueue.main.async { self.submittedRevision = .max }
                }
            }
            let drawStart = DispatchTime.now().uptimeNanoseconds
            guard let drawable = layer.nextDrawable(),
                  let command = commandQueue.makeCommandBuffer() else { return }
            let drawableReady = DispatchTime.now().uptimeNanoseconds
            let bounds = CGRect(origin: .zero, size: size)
            let scale = min(bounds.width / image.extent.width, bounds.height / image.extent.height)
            let width = image.extent.width * scale
            let height = image.extent.height * scale
            let rect = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2,
                              width: width, height: height)
            let transformed = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            let background = CIImage(color: .black).cropped(to: bounds)
            // Encode rendering and presentation in order; allow two bounded submissions.
            // Refresh callbacks consume the newest image instead of queueing old draws.
            context.render(transformed.composited(over: background), to: drawable.texture, commandBuffer: command,
                           bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            var marks = pendingMarks
            marks?.drawStart = drawStart
            marks?.drawableReady = drawableReady
            marks?.presentCall = DispatchTime.now().uptimeNanoseconds
            let finalMarks = marks
            #if !targetEnvironment(simulator)
            drawable.addPresentedHandler { [weak renderer = renderer] surface in
                renderer?.recordPresentation(revision: revision, time: surface.presentedTime, marks: finalMarks)
            }
            #endif
            command.present(drawable)
            command.addCompletedHandler { [self] completed in
                inFlight.signal()
                let failed = completed.status == .error
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if failed {
                        // Leave retries to the next refresh, avoiding an error spin.
                        self.submittedRevision = .max
                    } else if let view = self.view {
                        // Consume the latest mailbox value immediately; no FIFO of images.
                        self.draw(in: view)
                    }
                }
            }
            committed = true
            command.commit()
        }
    }
}

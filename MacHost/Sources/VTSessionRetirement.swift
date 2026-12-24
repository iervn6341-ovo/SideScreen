import Foundation
import VideoToolbox

/// The object a VideoToolbox output callback's refcon points at. It outlives
/// its encoder: the encoder is reached weakly, so a callback that arrives
/// during or after the encoder's teardown finds `nil` instead of freed memory.
final class EncoderCallbackBox<Owner: AnyObject> {
    weak var owner: Owner?
    init() {}
    var refcon: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    static func from(_ refcon: UnsafeMutableRawPointer) -> EncoderCallbackBox<Owner> {
        Unmanaged<EncoderCallbackBox<Owner>>.fromOpaque(refcon).takeUnretainedValue()
    }
}

/// Keeps invalidated compression sessions (and their callback boxes) alive for
/// a while before the last release.
///
/// VTEncoderXPCService can still deliver an encoded frame after
/// CompleteFrames + Invalidate return. If the session object is already
/// freed, VTEncoderSessionEmitEncodedFrame locks a mutex inside it and the
/// app dies with EXC_BAD_ACCESS at 0x40 on vtencoder-callback-queue. This was
/// seen when the iPad disconnected mid-stream and its strip sessions were
/// torn down (2026-11-08).
enum VTSessionRetirement {
    private static let queue = DispatchQueue(label: "com.sidescreen.vt-session-retirement", qos: .utility)
    static let graceSeconds: Double = 5

    /// Drains, invalidates, then holds `sessions` and `keepAlive` for `graceSeconds`.
    static func retire(_ sessions: [VTCompressionSession], keepAlive: AnyObject? = nil) {
        guard !sessions.isEmpty || keepAlive != nil else { return }
        for session in sessions {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        queue.asyncAfter(deadline: .now() + graceSeconds) {
            withExtendedLifetime((sessions, keepAlive)) {}
        }
    }
}

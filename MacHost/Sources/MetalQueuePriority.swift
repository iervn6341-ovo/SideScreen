import Metal

/// GPU priority for work the capture path waits on.
///
/// The desktop and video players keep the GPU busy, so a 1.5 ms filter ran for
/// 4-7 ms (p95 11) at the default priority. At the highest one it ran for about
/// 3.5 ms (p95 6), and frames bunched together a quarter as often (2026-12-24).
enum MetalQueuePriority {
    /// Foreground priorities on macOS 27: 0 high, 1 normal (default), 2 low.
    private static let high: UInt = 0
    private static let normal: UInt = 1

    /// Private Metal API, so the queue is left alone unless it looks exactly as
    /// expected: Metal aborts the process on a priority it does not know.
    @discardableResult
    static func raise(_ queue: MTLCommandQueue) -> Bool {
        let object = queue as AnyObject
        let getter = NSSelectorFromString("getGPUPriority"), setter = NSSelectorFromString("setGPUPriority:")
        guard object.responds(to: getter), object.responds(to: setter) else { return false }
        typealias Get = @convention(c) (AnyObject, Selector) -> UInt
        typealias Set = @convention(c) (AnyObject, Selector, UInt) -> Bool
        let get = unsafeBitCast(object.method(for: getter), to: Get.self)
        guard get(object, getter) == normal else { return false }
        _ = unsafeBitCast(object.method(for: setter), to: Set.self)(object, setter, high)
        return get(object, getter) == high
    }
}

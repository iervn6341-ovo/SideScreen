import Foundation

struct ActiveRateWindow {
    struct Sample: Equatable {
        let fps: Double
        let mbps: Double
    }

    private let reportIntervalNs: UInt64
    private let firstReportIntervalNs: UInt64
    private let idleResetNs: UInt64

    private var windowStartNs: UInt64?
    private var lastFrameNs: UInt64?
    private var bytes: UInt64 = 0
    private var frames: UInt64 = 0
    private var isFirstWindow = true

    init(
        reportIntervalNs: UInt64,
        firstReportIntervalNs: UInt64? = nil,
        idleResetNs: UInt64
    ) {
        self.reportIntervalNs = reportIntervalNs
        self.firstReportIntervalNs = firstReportIntervalNs ?? reportIntervalNs
        self.idleResetNs = idleResetNs
    }

    mutating func reset() {
        windowStartNs = nil
        lastFrameNs = nil
        bytes = 0
        frames = 0
        isFirstWindow = true
    }

    /// `countFrame` is false for the second and later strips of one captured frame.
    mutating func record(bytes newBytes: Int, nowNs: UInt64, countFrame: Bool = true) -> Sample? {
        let resumedAfterIdle = lastFrameNs.map {
            nowNs >= $0 && nowNs - $0 >= idleResetNs
        } ?? false

        if windowStartNs == nil || resumedAfterIdle {
            windowStartNs = nowNs
            lastFrameNs = nowNs
            bytes = 0
            frames = 0
            isFirstWindow = true
            return nil
        }

        lastFrameNs = nowNs
        bytes += UInt64(max(0, newBytes))
        if countFrame { frames += 1 }

        guard let start = windowStartNs, nowNs >= start else {
            reset()
            return nil
        }

        let elapsedNs = nowNs - start
        let requiredInterval = isFirstWindow ? firstReportIntervalNs : reportIntervalNs
        guard elapsedNs >= requiredInterval, elapsedNs > 0 else { return nil }

        let elapsedSeconds = Double(elapsedNs) / 1_000_000_000
        let sample = Sample(
            fps: Double(frames) / elapsedSeconds,
            mbps: Double(bytes * 8) / elapsedSeconds / 1_000_000
        )

        windowStartNs = nowNs
        bytes = 0
        frames = 0
        isFirstWindow = false
        return sample
    }
}

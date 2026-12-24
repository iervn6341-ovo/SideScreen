package com.sidescreen.app

internal data class ActiveRateSample(
    val fps: Double,
    val mbps: Double,
)

internal class ActiveRateWindow(
    private val reportIntervalNs: Long,
    private val firstReportIntervalNs: Long = reportIntervalNs,
    private val idleResetNs: Long,
) {
    private var windowStartNs: Long? = null
    private var lastFrameNs: Long? = null
    private var bytes = 0L
    private var frames = 0L
    private var isFirstWindow = true

    @Synchronized
    fun reset() {
        windowStartNs = null
        lastFrameNs = null
        bytes = 0
        frames = 0
        isFirstWindow = true
    }

    @Synchronized
    fun record(
        newBytes: Int,
        nowNs: Long,
        countFrame: Boolean = true,
    ): ActiveRateSample? {
        val resumedAfterIdle =
            lastFrameNs?.let { previous ->
                nowNs >= previous && nowNs - previous >= idleResetNs
            } ?: false

        if (windowStartNs == null || resumedAfterIdle) {
            windowStartNs = nowNs
            lastFrameNs = nowNs
            bytes = 0
            frames = 0
            isFirstWindow = true
            return null
        }

        lastFrameNs = nowNs
        bytes += newBytes.coerceAtLeast(0)
        if (countFrame) frames++

        val start = windowStartNs ?: return null
        if (nowNs < start) {
            reset()
            return null
        }

        val elapsedNs = nowNs - start
        val requiredInterval = if (isFirstWindow) firstReportIntervalNs else reportIntervalNs
        if (elapsedNs < requiredInterval || elapsedNs == 0L) return null

        val elapsedSeconds = elapsedNs / 1_000_000_000.0
        val sample =
            ActiveRateSample(
                fps = frames / elapsedSeconds,
                mbps = bytes * 8.0 / elapsedSeconds / 1_000_000.0,
            )

        windowStartNs = nowNs
        bytes = 0
        frames = 0
        isFirstWindow = false
        return sample
    }
}

package com.sidescreen.app

/**
 * Evens out how long each frame stays on screen. The Mac captures at a steady
 * rate, but encoding and Wi-Fi make frames arrive 6-34 ms apart (p5-p95), and
 * shown on arrival only about a third of a 60 fps stream stayed for the ideal
 * two refreshes of a 120 Hz panel (2026-12-24).
 *
 * It follows the average arrival rhythm. A frame ahead of it waits for its
 * turn, a frame behind it is shown at once. On the recorded arrival times that
 * doubles the evenly shown frames for about 4 ms of extra delay on average.
 * Nanoseconds of System.nanoTime. Not thread safe.
 */
internal class FramePacer(private val readTiming: () -> Timing?) {
    /**
     * [intervalNs] between captured frames, and [leadNs] that the display needs
     * between receiving a buffer and showing it.
     */
    data class Timing(val intervalNs: Long, val leadNs: Long) {
        companion object {
            /**
             * Null leaves frames unpaced: on a panel barely faster than the
             * stream, missing a refresh would cost a whole frame.
             */
            fun of(streamFps: Int, refreshHz: Float, leadNs: Long): Timing? =
                if (streamFps > 0 && refreshHz >= streamFps * 1.8f) Timing(1_000_000_000L / streamFps, leadNs) else null
        }
    }

    private var timing: Timing? = null
    private var timingReadNs: Long? = null

    /** When the last paced frame was due by the average rhythm. */
    private var dueNs = 0L
    private var lastArrivalNs = 0L
    private var samples = 0

    /** Desired presentation time for a frame that is ready at [arrivalNs]. */
    fun presentAt(arrivalNs: Long): Long {
        val interval = currentTiming(arrivalNs)?.intervalNs ?: return arrivalNs
        val sinceLastNs = arrivalNs - lastArrivalNs
        lastArrivalNs = arrivalNs
        // No steady motion (typing, a clock tick): nothing to smooth, so no wait.
        if (samples == 0 || sinceLastNs > interval * MAX_GAP_INTERVALS) {
            dueNs = arrivalNs
            samples = 1
            return arrivalNs
        }
        val steps = Math.floorDiv(arrivalNs - dueNs + (interval * LATE_SHARE).toLong(), interval).coerceAtLeast(1)
        val expectedNs = dueNs + steps * interval
        val errorNs = arrivalNs - expectedNs
        // A backlog arriving at once: show the newest now, do not queue it up.
        if (-errorNs > minOf((interval * MAX_WAIT_INTERVALS).toLong(), MAX_WAIT_NS)) return arrivalNs
        samples++
        dueNs = expectedNs + (errorNs * maxOf(FOLLOW_RATE, 1.0 / samples)).toLong()
        return if (dueNs > arrivalNs) dueNs + (timing?.leadNs ?: 0L) else arrivalNs
    }

    private fun currentTiming(nowNs: Long): Timing? {
        if (timingReadNs?.let { nowNs - it < TIMING_CHECK_NS } != true) {
            timingReadNs = nowNs
            val latest = readTiming()
            if (latest?.intervalNs != timing?.intervalNs) samples = 0
            timing = latest
        }
        return timing
    }

    private companion object {
        const val MAX_GAP_INTERVALS = 3.5
        const val MAX_WAIT_INTERVALS = 1.2
        const val MAX_WAIT_NS = 20_000_000L

        /** Up to 70% of an interval behind counts as late, beyond that as early for the next. */
        const val LATE_SHARE = 0.3
        const val FOLLOW_RATE = 0.05
        const val TIMING_CHECK_NS = 1_000_000_000L
    }
}

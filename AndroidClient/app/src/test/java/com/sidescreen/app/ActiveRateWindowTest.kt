package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ActiveRateWindowTest {
    @Test
    fun firstActiveSampleReportsWithoutWaitingFullSecond() {
        val window =
            ActiveRateWindow(
                reportIntervalNs = 1_000_000_000,
                firstReportIntervalNs = 250_000_000,
                idleResetNs = 500_000_000,
            )

        assertNull(window.record(1_000_000, 1_000_000_000))
        assertNull(window.record(1_000_000, 1_125_000_000))
        val sample = window.record(1_000_000, 1_250_000_000)

        assertEquals(8.0, sample?.fps ?: 0.0, 0.001)
        assertEquals(64.0, sample?.mbps ?: 0.0, 0.001)
    }

    @Test
    fun idleGapStartsFreshActiveWindow() {
        val window =
            ActiveRateWindow(
                reportIntervalNs = 250_000_000,
                idleResetNs = 500_000_000,
            )

        assertNull(window.record(10_000_000, 1_000_000_000))
        assertNull(window.record(1_000_000, 3_000_000_000))
        assertNull(window.record(1_000_000, 3_125_000_000))
        val sample = window.record(1_000_000, 3_250_000_000)

        assertEquals(8.0, sample?.fps ?: 0.0, 0.001)
        assertEquals(64.0, sample?.mbps ?: 0.0, 0.001)
    }

    @Test
    fun stripsOfOneFrameCountOnceButAllTheirBytesCount() {
        val window =
            ActiveRateWindow(
                reportIntervalNs = 1_000_000_000,
                idleResetNs = 500_000_000,
            )

        assertNull(window.record(0, 1_000_000_000))
        assertNull(window.record(1_000_000, 1_400_000_000))
        assertNull(window.record(1_000_000, 1_400_000_000, countFrame = false))
        assertNull(window.record(1_000_000, 1_800_000_000))
        val sample = window.record(1_000_000, 2_000_000_000, countFrame = false)

        assertEquals(2.0, sample?.fps ?: 0.0, 0.001)
        assertEquals(32.0, sample?.mbps ?: 0.0, 0.001)
    }

    @Test
    fun resetDropsPreviousCounters() {
        val window =
            ActiveRateWindow(
                reportIntervalNs = 250_000_000,
                idleResetNs = 500_000_000,
            )

        assertNull(window.record(10_000_000, 1_000_000_000))
        window.reset()
        assertNull(window.record(1_000_000, 2_000_000_000))
        assertNull(window.record(1_000_000, 2_125_000_000))
        val sample = window.record(1_000_000, 2_250_000_000)

        assertEquals(64.0, sample?.mbps ?: 0.0, 0.001)
    }
}

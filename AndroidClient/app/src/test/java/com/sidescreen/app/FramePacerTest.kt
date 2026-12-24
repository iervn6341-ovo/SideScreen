package com.sidescreen.app

import java.util.Random
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FramePacerTest {
    private val interval = 16_666_667L
    private val lead = 9_233_333L
    private val refresh = 8_333_333L

    private fun pacer() = FramePacer { FramePacer.Timing(interval, lead) }

    /** Extra wait per frame, without the time the display needs anyway. */
    private fun holds(arrivals: List<Long>): List<Long> {
        val pacer = pacer()
        return arrivals.map { arrival ->
            val present = pacer.presentAt(arrival)
            if (present == arrival) 0L else (present - lead - arrival).also { assertTrue(it > 0) }
        }
    }

    /** 60 fps with [jitterMs] of random delay, always in order. */
    private fun jittery(frames: Int, jitterMs: Double): List<Long> {
        val random = Random(7)
        var last = 0L
        return List(frames) { i ->
            val at = 1_000_000_000L + i * interval + (random.nextGaussian() * jitterMs * 1e6).toLong()
            maxOf(at, last).also { last = it }
        }
    }

    @Test
    fun steadyFramesAreHardlyHeld() {
        assertTrue(holds(List(300) { 1_000_000_000L + it * interval }).max() < 100_000L)
    }

    @Test
    fun lateFrameIsShownAtOnceAndEarlyFrameWaitsForItsTurn() {
        val pacer = pacer()
        repeat(100) { pacer.presentAt(it * interval) }
        val late = 100 * interval + 6_000_000L
        assertEquals(late, pacer.presentAt(late))
        val early = 101 * interval - 5_000_000L
        val target = 101 * interval + lead
        assertEquals(target.toDouble(), pacer.presentAt(early).toDouble(), 600_000.0)
    }

    @Test
    fun jitterIsEvenedOutForAFewMilliseconds() {
        val arrivals = jittery(2_000, 6.0)
        val holds = holds(arrivals)
        fun evenShare(times: List<Long>): Double {
            val shown = times.map { Math.floorDiv(it + lead, refresh) + 1 }
            return shown.zipWithNext { a, b -> b - a }.count { it == 2L } / (times.size - 1.0)
        }
        val before = evenShare(arrivals)
        val after = evenShare(arrivals.zip(holds) { a, h -> a + h })
        assertTrue("$before -> $after", after > before + 0.25)
        assertTrue("${holds.average()}", holds.average() < 6_000_000.0)
        assertTrue(holds.max() <= 20_000_000L)
    }

    @Test
    fun backlogAfterAStallDoesNotLeaveLastingDelay() {
        // Frames 100-106 are stuck and arrive together, then the rhythm goes on.
        val arrivals =
            List(300) { i -> 1_000_000_000L + (if (i in 100..106) 107 * interval - (107 - i) * 200_000L else i * interval) }
        val holds = holds(arrivals)
        assertTrue(holds.max() <= 20_000_000L)
        assertTrue("${holds.drop(140).max()}", holds.drop(140).max() < 2_000_000L)
    }

    @Test
    fun occasionalUpdatesAreNeverHeld() {
        val random = Random(3)
        var now = 0L
        assertEquals(0L, holds(List(200) { now += 70_000_000L + random.nextInt(300_000_000); now }).max())
    }

    @Test
    fun onlyAPanelClearlyFasterThanTheStreamIsPaced() {
        assertNotNull(FramePacer.Timing.of(60, 120f, lead))
        assertNull(FramePacer.Timing.of(60, 60f, lead))
        assertNull(FramePacer.Timing.of(120, 120f, lead))
        assertNull(FramePacer.Timing.of(0, 120f, lead)) // old host: rate unknown
        assertEquals(5L, FramePacer { null }.presentAt(5L))
    }

    @Test
    fun rateChangeStartsANewRhythm() {
        var timing: FramePacer.Timing? = FramePacer.Timing(interval, lead)
        val pacer = FramePacer { timing }
        repeat(30) { pacer.presentAt(it * interval) }
        timing = null
        val later = 30 * interval + 1_000_000_000L
        assertEquals(later, pacer.presentAt(later))
        assertEquals(later + 1_000_000L, pacer.presentAt(later + 1_000_000L))
    }
}

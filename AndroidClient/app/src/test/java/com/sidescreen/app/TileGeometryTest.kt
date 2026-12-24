package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class TileGeometryTest {
    private val strips = listOf(0 to 304, 304 to 304, 608 to 304, 912 to 288)

    @Test
    fun acceptsContiguousLayoutAndRejectsInconsistentOnes() {
        assertNotNull(TileGeometry.of(1920, 1200, strips))
        assertNull(TileGeometry.of(1920, 1200, strips.dropLast(1))) // does not cover the frame
        assertNull(TileGeometry.of(1920, 1200, listOf(0 to 600, 610 to 590))) // gap
        assertNull(TileGeometry.of(1920, 1200, emptyList()))
        assertNull(TileGeometry.of(1920, 1200, List(5) { it * 240 to 240 })) // more strips than supported
    }

    @Test
    fun viewBoundsAreContiguousWholePixelsAtAnyScale() {
        val geometry = TileGeometry.of(1920, 1200, strips)!!
        for (viewHeight in listOf(1200, 1752, 1600, 1031, 777)) {
            val bounds = geometry.viewBounds(viewHeight)
            assertEquals(0, bounds.first().first)
            assertEquals(viewHeight - 1, bounds.last().last)
            for (i in 1 until bounds.size) assertEquals(bounds[i - 1].last + 1, bounds[i].first) // no gap, no overlap
        }
    }

    @org.junit.Test
    fun frameGroupPrefixIsReadAndRemoved() {
        val buffer = byteArrayOf(0x01, 0x02, 0x03, 0xFF.toByte(), 0b1010, 0, 0, 0, 1, 9, 77)
        val group = TileFrameGroup.strip(buffer, 10)
        org.junit.Assert.assertEquals(TileFrameGroup(0x010203FFL, 0b1010), group)
        org.junit.Assert.assertArrayEquals(byteArrayOf(0, 0, 0, 1, 9), buffer.copyOf(5))
        org.junit.Assert.assertNull(TileFrameGroup.strip(ByteArray(5), 5))
    }

    @org.junit.Test
    fun tcpStripHeaderIsParsedAndValidated() {
        fun stream(vararg b: Int) = java.io.DataInputStream(java.io.ByteArrayInputStream(ByteArray(b.size) { b[it].toByte() }))
        org.junit.Assert.assertEquals(
            TileTcpFrameHeader(3, true, 0x0102),
            TileTcpFrameHeader.read(stream(3, 1, 0, 0, 1, 2), 1024),
        )
        org.junit.Assert.assertFalse(TileTcpFrameHeader.read(stream(0, 0, 0, 0, 0, 1), 1024).isKeyframe)
        for (bad in listOf(stream(0, 0, 0, 0, 0, 0), stream(0, 0, 0, 0, 8, 0))) {
            org.junit.Assert.assertThrows(java.io.IOException::class.java) { TileTcpFrameHeader.read(bad, 1024) }
        }
    }

    private class GateHarness {
        val timers = mutableListOf<() -> Unit>()
        val released = mutableListOf<Pair<Int, Long>>()
        var waitMs = 33L
        val delays = mutableListOf<Long>()
        val gate = TileFrameGate(schedule = { delay, block -> delays += delay; timers += block }, timeoutMs = { waitMs }, now = { 99L })
        fun arrive(tile: Int, id: Long, strips: Int) =
            gate.arrived(tile, TileFrameGroup(id, strips)) { released += tile to id }
    }

    @org.junit.Test
    fun gateReleasesAFrameOnlyWhenWholeInStripOrder() {
        val h = GateHarness()
        h.arrive(2, 1, 0b0101)
        org.junit.Assert.assertTrue(h.released.isEmpty())
        h.arrive(0, 1, 0b0101)
        assertEquals(listOf(0 to 1L, 2 to 1L), h.released)
        assertEquals(1 to 0, h.gate.takeCounts())
    }

    @org.junit.Test
    fun gateTimeoutShowsWhatArrivedAndLateStripStillShows() {
        val h = GateHarness()
        h.arrive(0, 1, 0b0011)
        h.timers.single().invoke()
        assertEquals(listOf(0 to 1L), h.released)
        h.arrive(1, 1, 0b0011)
        assertEquals(listOf(0 to 1L, 1 to 1L), h.released)
        assertEquals(0 to 2, h.gate.takeCounts())
    }

    @org.junit.Test
    fun gateDoesNotWaitForABrokenStripUntilItsImageReturns() {
        val h = GateHarness()
        h.gate.stripBroke(1)
        h.arrive(0, 1, 0b0011)
        assertEquals(listOf(0 to 1L), h.released)
        h.arrive(1, 2, 0b0010)
        assertEquals(1 to 2L, h.released.last())
        // Strip 1 is back, so its next frame waits for it again.
        h.arrive(0, 3, 0b0011)
        assertEquals(2, h.released.size)
        h.arrive(1, 3, 0b0011)
        assertEquals(4, h.released.size)
    }

    @org.junit.Test
    fun gateNewerWholeFrameCarriesOlderOnesWithIt() {
        val h = GateHarness()
        h.arrive(0, 1, 0b0011)
        h.arrive(2, 2, 0b0100)
        assertEquals(listOf(0 to 1L, 2 to 2L), h.released)
        h.timers.forEach { it() }
        assertEquals(2, h.released.size)
    }

    @org.junit.Test
    fun gateGivesAllStripsOfAFrameThePacedTime() {
        var clock = 0L
        val shown = mutableListOf<Pair<Int, Long>>()
        val gate =
            TileFrameGate(
                schedule = { _, _ -> },
                now = { clock },
                pacer = FramePacer { FramePacer.Timing(intervalNs = 16_000_000L, leadNs = 9_000_000L) },
            )
        listOf(0L, 16_000_000L, 32_000_000L, 40_000_000L).forEachIndexed { id, time ->
            clock = time
            for (tile in 0..1) gate.arrived(tile, TileFrameGroup(id + 1L, 0b0011)) { shown += tile to it }
        }
        val (first, second) = shown.takeLast(2)
        assertEquals(first.second, second.second)
        // 8 ms early: held for the rhythm, plus the time the display needs.
        org.junit.Assert.assertTrue("${first.second}", first.second > 40_000_000L + 9_000_000L)
    }

    @org.junit.Test
    fun gateWaitFollowsTheNetworkWait() {
        val h = GateHarness()
        h.arrive(0, 1, 0b0011)
        h.waitMs = 114L
        h.arrive(0, 2, 0b0011)
        assertEquals(listOf(33L, 114L), h.delays)
    }

    @Test
    fun closingGateDiscardsHeldFramesAndIgnoresLateCallbacks() {
        val h = GateHarness()
        h.arrive(0, 1, 0b0011)
        h.gate.close()
        h.timers.forEach { it() }
        h.arrive(1, 1, 0b0011)
        h.gate.stripBroke(1)
        h.arrive(0, 2, 0b0001)
        h.gate.close()
        assertEquals(emptyList<Pair<Int, Long>>(), h.released)
        assertEquals(0 to 0, h.gate.takeCounts())
        assertEquals(1, h.timers.size)
    }
}

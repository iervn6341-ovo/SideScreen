package com.sidescreen.app

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

class UdpFrameReassemblerTest {
    private val delivered = mutableListOf<ReassembledUdpFrame>()
    private val released = mutableListOf<ByteArray>()
    private val losses = mutableListOf<String>()

    private fun reassembler() =
        UdpFrameReassembler(
            acquireBuffer = { ByteArray(it) },
            releaseBuffer = { released += it },
            onFrame = { delivered += it },
            onLoss = { losses += it },
        )

    @Test
    fun namesWhyAFrameWasGivenUpAndCountsItsLateFragments() {
        val kinds = mutableListOf<UdpLossKind>()
        var late = 0
        val reassembler =
            UdpFrameReassembler(
                acquireBuffer = { ByteArray(it) },
                releaseBuffer = { released += it },
                onFrame = { delivered += it },
                onLoss = { losses += it },
                onLossKind = { kinds += it },
                onLateFragment = { late++ },
            )
        val payload = ByteArray(1200) { 0x11 }

        // The next frame starts after the reorder grace: a wait-based gap.
        reassembler.acceptPacket(packet(10, 0, 2, false, payload), 1210, 0)
        reassembler.acceptPacket(packet(11, 0, 2, false, payload), 1210, 13_000_000)
        assertEquals(listOf(UdpLossKind.GAP_WAITED), kinds)
        assertEquals(0, late)

        // The rest of frame 10 turns up after all: the wait was too short.
        reassembler.acceptPacket(packet(10, 1, 2, false, byteArrayOf(0x22)), 11, 14_000_000)
        assertEquals(1, late)

        // A new keyframe recovers; a later frame isn't "late".
        reassembler.acceptPacket(packet(12, 0, 1, true, byteArrayOf(0x33)), 11, 15_000_000)
        reassembler.acceptPacket(packet(13, 0, 1, false, byteArrayOf(0x44)), 11, 16_000_000)
        assertEquals(1, late)

        // Two newer frames start at once, however young the incomplete one is.
        reassembler.acceptPacket(packet(14, 0, 2, false, payload), 1210, 17_000_000)
        reassembler.acceptPacket(packet(15, 0, 2, false, payload), 1210, 17_100_000)
        reassembler.acceptPacket(packet(16, 0, 2, false, payload), 1210, 17_200_000)
        assertEquals(listOf(UdpLossKind.GAP_WAITED, UdpLossKind.GAP_SKIPPED), kinds)
    }

    @Test
    fun lateFragmentsStretchTheDeadlineSoTheNextSlowFrameIsKept() {
        val kinds = mutableListOf<UdpLossKind>()
        val ms = 1_000_000L
        val reassembler =
            UdpFrameReassembler(
                acquireBuffer = { ByteArray(it) },
                releaseBuffer = { released += it },
                onFrame = { delivered += it },
                onLoss = { losses += it },
                onLossKind = { kinds += it },
            )
        val payload = ByteArray(1200) { 0x11 }
        assertEquals(50L, reassembler.deadlineMs)

        // Frame 1 stalls past the 50 ms deadline and is given up.
        reassembler.acceptPacket(packet(1, 0, 2, true, payload), 1210, 0)
        reassembler.expire(50 * ms)
        assertEquals(listOf(UdpLossKind.DEADLINE), kinds)
        // Its tail turns up 90 ms after its first fragment: Wi-Fi was late, not lossy.
        reassembler.acceptPacket(packet(1, 1, 2, true, byteArrayOf(0x22)), 11, 90 * ms)
        assertEquals(105L, reassembler.deadlineMs)

        // The next equally slow frame is now waited for and delivered.
        reassembler.acceptPacket(packet(2, 0, 2, true, payload), 1210, 100 * ms)
        reassembler.expire(160 * ms)
        reassembler.acceptPacket(packet(2, 1, 2, true, byteArrayOf(0x33)), 11, 190 * ms)
        assertEquals(1, kinds.size)
        assertEquals(2L, delivered.last().frameId)

        // A calm link goes back to the short wait.
        reassembler.expire(10_300 * ms)
        assertEquals(50L, reassembler.deadlineMs)
    }

    @Test
    fun deliversFragmentsInOrder() {
        val reassembler = reassembler()
        val firstPayload = ByteArray(1200) { 0x11 }
        val finalPayload = byteArrayOf(0x22, 0x33)

        reassembler.acceptPacket(packet(1, 0, 2, false, firstPayload), 1210, 0)
        reassembler.acceptPacket(packet(1, 1, 2, false, finalPayload), 12, 1_000_000)

        assertEquals(1, delivered.size)
        assertEquals(1202, delivered.single().size)
        assertArrayEquals(firstPayload, delivered.single().buffer.copyOfRange(0, 1200))
        assertArrayEquals(finalPayload, delivered.single().buffer.copyOfRange(1200, 1202))
        assertEquals(0, losses.size)
    }

    @Test
    fun toleratesFinalFragmentArrivingAfterNextFrame() {
        val reassembler = reassembler()
        val firstPayload = ByteArray(1200) { 0x41 }

        reassembler.acceptPacket(packet(10, 0, 2, false, firstPayload), 1210, 0)
        reassembler.acceptPacket(packet(11, 0, 1, false, byteArrayOf(0x55)), 11, 2_000_000)
        assertEquals(0, delivered.size)

        reassembler.acceptPacket(packet(10, 1, 2, false, byteArrayOf(0x42)), 11, 4_000_000)

        assertEquals(listOf(10L, 11L), delivered.map { it.frameId })
        assertEquals(0, losses.size)
    }

    @Test
    fun missingFrameWaitsForKeyframeWithoutDeliveringBrokenChain() {
        val reassembler = reassembler()

        reassembler.acceptPacket(packet(1, 0, 1, true, byteArrayOf(1)), 11, 0)
        reassembler.acceptPacket(packet(3, 0, 1, false, byteArrayOf(3)), 11, 2_000_000)
        reassembler.acceptPacket(packet(4, 0, 1, false, byteArrayOf(4)), 11, 4_000_000)
        reassembler.acceptPacket(packet(5, 0, 1, false, byteArrayOf(5)), 11, 6_000_000)
        reassembler.acceptPacket(packet(6, 0, 1, true, byteArrayOf(6)), 11, 8_000_000)

        assertEquals(listOf(1L, 6L), delivered.map { it.frameId })
        assertEquals(1, losses.size)
    }

    @Test
    fun lastMissingFragmentExpiresWithoutWaitingForNextMotion() {
        val r = reassembler()
        r.acceptPacket(packet(1, 0, 2, true, ByteArray(1200)), 1210, 0)
        assertEquals(50, r.receiveTimeoutMs(0))
        r.expire(51_000_000)
        assertEquals(1, losses.size)
        assertEquals(2000, r.receiveTimeoutMs(52_000_000))
        r.acceptPacket(packet(2, 0, 1, true, byteArrayOf(1)), 11, 2_000_000_000)
        r.acceptPacket(packet(3, 0, 1, false, byteArrayOf(2)), 11, 4_000_000_000)
        assertEquals(listOf(2L, 3L), delivered.map { it.frameId })
    }

    @Test
    fun asksAgainWhenTheRequestedKeyframeNeverArrives() {
        val ms = 1_000_000L
        val reassembler = reassembler()
        val one = byteArrayOf(0x11)

        reassembler.acceptPacket(packet(1, 0, 1, true, one), 11, 0)
        // Frame 2 is lost; frames 3 and 4 reveal the gap: one IDR request.
        reassembler.acceptPacket(packet(3, 0, 1, false, one), 11, 1 * ms)
        reassembler.acceptPacket(packet(4, 0, 1, false, one), 11, 2 * ms)
        assertEquals(1, losses.size)

        // The IDR is lost whole. P-frames alone keep arriving: they are
        // dropped, and after a second the strip asks again, at most once a second.
        reassembler.acceptPacket(packet(5, 0, 1, false, one), 11, 500 * ms)
        assertEquals(1, losses.size)
        reassembler.acceptPacket(packet(6, 0, 1, false, one), 11, 1_100 * ms)
        assertEquals(2, losses.size)
        reassembler.acceptPacket(packet(7, 0, 1, false, one), 11, 1_500 * ms)
        assertEquals(2, losses.size)

        // An IDR in flight is not asked for again, and the P-frame that
        // overtakes its tail is kept, so the recovered chain is not broken again.
        reassembler.acceptPacket(packet(8, 0, 2, true, ByteArray(1200)), 1210, 2_200 * ms)
        reassembler.acceptPacket(packet(9, 0, 1, false, one), 11, 2_205 * ms)
        assertEquals(2, losses.size)
        reassembler.acceptPacket(packet(8, 1, 2, true, one), 11, 2_210 * ms)
        reassembler.acceptPacket(packet(10, 0, 1, false, one), 11, 2_220 * ms)
        assertEquals(listOf(1L, 8L, 9L, 10L), delivered.map { it.frameId })
        assertEquals(2, losses.size)
    }

    private fun packet(
        frameId: Long,
        fragmentIndex: Int,
        fragmentCount: Int,
        keyframe: Boolean,
        payload: ByteArray,
    ): ByteArray {
        val packet = ByteArray(10 + payload.size)
        packet[0] = (frameId ushr 24).toByte()
        packet[1] = (frameId ushr 16).toByte()
        packet[2] = (frameId ushr 8).toByte()
        packet[3] = frameId.toByte()
        packet[4] = (fragmentIndex ushr 8).toByte()
        packet[5] = fragmentIndex.toByte()
        packet[6] = (fragmentCount ushr 8).toByte()
        packet[7] = fragmentCount.toByte()
        packet[8] = if (keyframe) 1 else 0
        payload.copyInto(packet, destinationOffset = 10)
        return packet
    }
}

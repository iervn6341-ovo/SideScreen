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

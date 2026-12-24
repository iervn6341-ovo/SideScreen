package com.sidescreen.app

import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.EOFException
import org.junit.Assert.*
import org.junit.Test

class StreamExtensionPacketTest {
    @Test fun byteLengthUsesUtf8AndConsumesExactlyOnePacket() {
        val body = "{\"version\":1,\"kind\":\"future\",\"name\":\"平板\"}"
        val bytes = StreamExtensionPacket.encode(body)
        val input = DataInputStream(ByteArrayInputStream(bytes + byteArrayOf(7, 1)))
        assertEquals(20, input.readUnsignedByte())
        assertEquals(body, StreamExtensionPacket.read(input))
        assertEquals(7, input.readUnsignedByte())
        assertEquals(1, input.readUnsignedByte())
    }
    @Test(expected = IllegalArgumentException::class) fun rejectsHugePayload() {
        StreamExtensionPacket.encode("x".repeat(4097))
    }
    @Test(expected = IllegalArgumentException::class) fun rejectsWrongNamespace() {
        StreamExtensionPacket.read(DataInputStream(ByteArrayInputStream("WRNG".toByteArray())))
    }
    @Test(expected = EOFException::class) fun truncatedFrameDoesNotParseFollowingGarbage() {
        val bytes = StreamExtensionPacket.encode("{\"version\":1}")
        StreamExtensionPacket.read(DataInputStream(ByteArrayInputStream(bytes.copyOfRange(1, bytes.size - 1))))
    }
    @Test fun readsAcrossSingleByteChunks() {
        val body = "{\"version\":1,\"kind\":\"capabilities\"}"
        val bytes = StreamExtensionPacket.encode(body).drop(1).toByteArray()
        val fragmented = object : ByteArrayInputStream(bytes) {
            override fun read(b: ByteArray, off: Int, len: Int) = super.read(b, off, minOf(1, len))
        }
        assertEquals(body, StreamExtensionPacket.read(DataInputStream(fragmented)))
    }
}

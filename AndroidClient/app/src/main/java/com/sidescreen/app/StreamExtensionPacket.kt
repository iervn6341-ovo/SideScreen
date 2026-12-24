package com.sidescreen.app

import java.io.DataInputStream
import java.nio.ByteBuffer

/** Type 19 opt-in precedes all payload-bearing type 20 messages. */
object StreamExtensionPacket {
    private val magic = "SSX1".toByteArray(Charsets.US_ASCII)
    fun encode(json: String): ByteArray {
        val body = json.toByteArray(Charsets.UTF_8)
        require(body.size in 1..4096) { "Invalid extension length" }
        return ByteBuffer.allocate(7 + body.size).put(20.toByte()).put(magic)
            .putShort(body.size.toShort()).put(body).array()
    }
    /** Caller has consumed the type byte; readFully handles fragmented TCP. */
    fun read(input: DataInputStream): String {
        val header = ByteArray(4); input.readFully(header)
        require(header.contentEquals(magic)) { "Invalid extension namespace" }
        val length = input.readUnsignedShort()
        require(length in 1..4096) { "Invalid extension length" }
        val body = ByteArray(length); input.readFully(body)
        return String(body, Charsets.UTF_8)
    }
}

package com.sidescreen.app

import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.math.abs

/** Verifies the short-lived Wi-Fi endpoint read from the Mac over BLE GATT. */
internal object BleDiscoveryProtocol {
    const val SERVICE_UUID = "7A1E0001-6B2C-4D91-A1F0-5D0E531D5001"
    const val ENDPOINT_CHARACTERISTIC_UUID = "7A1E0002-6B2C-4D91-A1F0-5D0E531D5001"

    private const val PAYLOAD_SIZE = 31
    private const val PREFIX_SIZE = 15
    private const val TAG_SIZE = 16
    private const val VERSION = 1
    private const val SLOT_SECONDS = 30L
    private const val MAX_SLOT_SKEW = 1L
    private val MAGIC = byteArrayOf(0x53, 0x53, 0x42, 0x31) // "SSB1"

    data class Endpoint(
        val host: String,
        val port: Int,
    )

    /**
     * Wire format:
     * [magic 4][version 1][unix slot u32][TCP port u16][IPv4 4][HMAC tag 16]
     *
     * The pairing token is never sent over BLE. It authenticates the preceding
     * 15 bytes with HMAC-SHA256 truncated to 128 bits, binding freshness and the
     * complete Wi-Fi endpoint to the QR-established pairing.
     */
    fun decodeAndVerify(
        payload: ByteArray,
        token: ByteArray,
        nowEpochSeconds: Long = System.currentTimeMillis() / 1000L,
    ): Endpoint? {
        if (payload.size != PAYLOAD_SIZE || token.size != 32) return null
        if (!payload.copyOfRange(0, MAGIC.size).contentEquals(MAGIC)) return null
        if ((payload[4].toInt() and 0xFF) != VERSION) return null

        val buffer = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
        buffer.position(5)
        val slot = buffer.int.toLong() and 0xFFFF_FFFFL
        val currentSlot = nowEpochSeconds.coerceAtLeast(0L) / SLOT_SECONDS
        if (abs(currentSlot - slot) > MAX_SLOT_SKEW) return null

        val port = buffer.short.toInt() and 0xFFFF
        if (port !in 1..65535) return null
        val addressBytes = ByteArray(4)
        buffer.get(addressBytes)

        val expectedTag =
            Mac.getInstance("HmacSHA256").run {
                init(SecretKeySpec(token, "HmacSHA256"))
                doFinal(payload.copyOfRange(0, PREFIX_SIZE)).copyOf(TAG_SIZE)
            }
        val receivedTag = payload.copyOfRange(PREFIX_SIZE, PAYLOAD_SIZE)
        if (!MessageDigest.isEqual(expectedTag, receivedTag)) return null

        val host = InetAddress.getByAddress(addressBytes).hostAddress ?: return null
        return Endpoint(host = host, port = port)
    }
}

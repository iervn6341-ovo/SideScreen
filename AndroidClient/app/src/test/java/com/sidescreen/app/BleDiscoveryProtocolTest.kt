package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class BleDiscoveryProtocolTest {
    @Test
    fun decodesSwiftGoldenPayload() {
        val payload = hex("53534231010360aa2ad431c0a80402ae6471bf396ef678056bf83b81836ccb")
        val token = ByteArray(32) { it.toByte() }

        assertEquals(
            BleDiscoveryProtocol.Endpoint("192.168.4.2", 54_321),
            BleDiscoveryProtocol.decodeAndVerify(payload, token, nowEpochSeconds = 1_700_000_000),
        )
    }

    @Test
    fun rejectsTamperedEndpoint() {
        val payload = hex("53534231010360aa2ad431c0a80402ae6471bf396ef678056bf83b81836ccb")
        payload[13] = 5

        assertNull(
            BleDiscoveryProtocol.decodeAndVerify(
                payload,
                ByteArray(32) { it.toByte() },
                nowEpochSeconds = 1_700_000_000,
            ),
        )
    }

    @Test
    fun rejectsExpiredAndWrongToken() {
        val payload = hex("53534231010360aa2ad431c0a80402ae6471bf396ef678056bf83b81836ccb")

        assertNull(
            BleDiscoveryProtocol.decodeAndVerify(
                payload,
                ByteArray(32) { it.toByte() },
                nowEpochSeconds = 1_700_000_120,
            ),
        )
        assertNull(
            BleDiscoveryProtocol.decodeAndVerify(
                payload,
                ByteArray(32) { (it + 1).toByte() },
                nowEpochSeconds = 1_700_000_000,
            ),
        )
    }

    private fun hex(value: String): ByteArray =
        value.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
}

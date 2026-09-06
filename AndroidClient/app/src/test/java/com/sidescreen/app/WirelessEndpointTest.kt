package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class WirelessEndpointTest {
    @Test
    fun parsesIpv4AndPort() {
        assertEquals(
            WirelessEndpoint.Parsed("192.168.1.42", 8888),
            WirelessEndpoint.parse(" 192.168.1.42 ", "8888"),
        )
    }

    @Test
    fun acceptsLocalHostname() {
        assertEquals(
            WirelessEndpoint.Parsed("studio-mac.local", 9000),
            WirelessEndpoint.parse("studio-mac.local", "9000"),
        )
    }

    @Test
    fun normalizesBracketedIpv6() {
        assertEquals(
            WirelessEndpoint.Parsed("fe80::1", 8888),
            WirelessEndpoint.parse("[fe80::1]", "8888"),
        )
    }

    @Test
    fun rejectsInvalidAddressOrPort() {
        assertNull(WirelessEndpoint.parse("192.168.1.999", "8888"))
        assertNull(WirelessEndpoint.parse("bad host", "8888"))
        assertNull(WirelessEndpoint.parse("192.168.1.42", "0"))
        assertNull(WirelessEndpoint.parse("192.168.1.42", "65536"))
    }
}

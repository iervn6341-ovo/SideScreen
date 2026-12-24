package com.sidescreen.app

import java.net.InetAddress
import org.junit.Assert.*
import org.junit.Test

class LanServiceEndpointTest {
    private val token = ByteArray(32) { it.toByte() }
    private val txt = mapOf("v" to "1", "name" to "Studio Mac", "display" to "2",
        "pair" to "630dcd2966c4336691125448bbb25b4f").mapValues { it.value.toByteArray() }

    private fun endpoint(id: String = "Studio Mac - Display 2", port: Int = 8892) =
        LanServiceEndpoint.parse(id, InetAddress.getByName("192.168.1.10"), port, txt)!!

    @Test fun readsMacMetadataAndRequiresMatchingQRForSelectedDisplay() {
        val found = endpoint()
        assertEquals("Studio Mac · Display 2", found.label)
        assertEquals("192.168.1.10", found.host)
        assertEquals(8892, found.port)
        assertEquals(txt["pair"]!!.toString(Charsets.UTF_8), LanServiceEndpoint.pairingId(token))
        assertTrue(found.matchesPairing(token, 8892))
        assertFalse(found.matchesPairing(token, 8888))
        assertFalse(found.matchesPairing(ByteArray(32) { 1 }, 8892))
        assertFalse(found.matchesPairing(ByteArray(31), 8892))
    }

    @Test fun legacyOrInvalidCodeCapabilityStillAllowsQRPairing() {
        val address = InetAddress.getByName("192.168.1.10")
        assertNull(LanServiceEndpoint.parse("Mac", address, 8892, txt)!!.codePort)
        assertNull(LanServiceEndpoint.parse("Mac", address, 8892, txt + ("cp" to "bad".toByteArray()))!!.codePort)
        assertEquals(8895, LanServiceEndpoint.parse("Mac", address, 8892, txt + ("cp" to "8895".toByteArray()))!!.codePort)
    }

    @Test fun rejectsUnrelatedOrMalformedServicesAndUnsafeAddresses() {
        val address = InetAddress.getByName("192.168.1.10")
        for ((key, value) in listOf("v" to "2", "display" to "0", "display" to "17",
            "pair" to "not-a-fingerprint", "name" to "\n")) {
            assertNull(LanServiceEndpoint.parse("service", address, 8892, txt + (key to value.toByteArray())))
        }
        assertNull(LanServiceEndpoint.parse("service", address, 8892, txt - "pair"))
        for (host in listOf("0.0.0.0", "127.0.0.1", "224.0.0.251", "::1")) {
            assertNull(LanServiceEndpoint.parse("service", InetAddress.getByName(host), 8892, txt))
        }
        assertNull(LanServiceEndpoint.parse("service", address, 0, txt))
        assertNull(LanServiceEndpoint.parse("service", null, 8892, txt))
    }

    @Test fun lateResolutionCannotRestoreALostServiceOrAnOldScan() {
        val directory = LanServiceDirectory()
        val first = directory.found("a")
        directory.lost("a")
        directory.resolved("a", first, endpoint("a"))
        assertTrue(directory.snapshot().isEmpty())
        val second = directory.found("a")
        directory.resolved("a", second, endpoint("a"))
        directory.clear()
        val third = directory.found("a")
        directory.resolved("a", second, endpoint("a"))
        assertTrue(directory.snapshot().isEmpty())
        directory.resolved("a", third, endpoint("a"))
        assertEquals(listOf(endpoint("a")), directory.snapshot())
    }

    @Test fun sameNamedMacsAndMultipleDisplaysStaySeparateAndUpdatesReplaceOldAddresses() {
        val directory = LanServiceDirectory()
        for (id in listOf("Mac - Display 2", "Mac - Display 2 (2)")) {
            val revision = directory.found(id)
            directory.resolved(id, revision, endpoint(id))
        }
        assertEquals(2, directory.snapshot().size)
        val revision = directory.found("Mac - Display 2")
        directory.resolved("Mac - Display 2", revision, endpoint("Mac - Display 2", 9000))
        assertEquals(2, directory.snapshot().size)
        assertEquals(9000, directory.snapshot().first().port)
    }
}

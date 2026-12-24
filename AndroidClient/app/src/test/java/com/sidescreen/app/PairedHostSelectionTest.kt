package com.sidescreen.app

import org.junit.Assert.*
import org.junit.Test

class PairedHostSelectionTest {
    private fun mac(name: String, token: Int, port: Int = 54321, host: String = "192.168.1.2") =
        PairedHostStorage.Entry(host, port, ByteArray(32) { token.toByte() }, name)

    @Test fun pairingAnotherMacPreservesTheFirstAndSwitchingDoesNotDuplicateIt() {
        val first = mac("Studio", 1); val second = mac("Laptop", 2)
        val saved = rememberPairedHost(rememberPairedHost(emptyList(), first), second)
        assertEquals(listOf(second, first), saved)
        assertEquals(listOf(first, second), rememberPairedHost(saved, first))
    }
    @Test fun changedAddressUpdatesOnlyItsDisplayAndIdenticalNamesDoNotMergeDifferentMacs() {
        val first = mac("Mac", 1); val otherDisplay = mac("Mac", 1, 54325); val otherMac = mac("Mac", 2)
        val updated = first.copy(host = "192.168.1.50")
        val saved = rememberPairedHost(listOf(first, otherDisplay, otherMac), updated)
        assertEquals(listOf(updated, otherDisplay, otherMac), saved)
    }
}

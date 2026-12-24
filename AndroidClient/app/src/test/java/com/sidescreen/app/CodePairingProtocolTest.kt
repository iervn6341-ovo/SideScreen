package com.sidescreen.app

import java.math.BigInteger
import java.util.Properties
import org.junit.Assert.*
import org.junit.Test

class CodePairingProtocolTest {
    private val v = Properties().apply {
        CodePairingProtocolTest::class.java.getResourceAsStream("/pairing-vector.properties")!!.use { load(it) }
    }
    private fun vector(key: String) = v.getProperty(key)
    private fun attempt(code: String = vector("code")) = CodePairingProtocol(code, vector("port").toInt(), vector("pair"),
        BigInteger(vector("privateA"), 16), CodePairingProtocol.unhex(vector("clientNonce"), 16))
    private fun challenge() = mapOf("v" to "1", "port" to vector("port"), "pair" to vector("pair"),
        "B" to vector("B"), "s" to vector("salt"), "nonce" to vector("serverNonce"))
    @Test fun agreesWithIndependentPythonSRPAndAppleEncryptedGrant() {
        val client = attempt()
        assertEquals(vector("A"), client.hello["A"])
        assertEquals(vector("proof"), client.answer(challenge())["proof"])
        val payload = client.finish(mapOf("v" to "1", "proof" to vector("serverProof"), "box" to vector("box")))
            .toString(Charsets.UTF_8)
        assertTrue(payload.contains(vector("token"))); assertTrue(payload.contains("Test Mac"))
        assertTrue(payload.contains("192.168.1.10"))
    }
    @Test fun wrongCodeCannotVerifyTheServerOrDecryptTheGrant() {
        val client = attempt("012346"); assertNotEquals(vector("proof"), client.answer(challenge())["proof"])
        assertThrows(Exception::class.java) {
            client.finish(mapOf("v" to "1", "proof" to vector("serverProof"), "box" to vector("box")))
        }
    }
    @Test fun rejectsWrongDisplayInvalidGroupElementAndModifiedCiphertext() {
        assertThrows(Exception::class.java) { attempt().answer(challenge() + ("port" to "54322")) }
        assertThrows(Exception::class.java) { attempt().answer(challenge() + ("B" to "00".repeat(256))) }
        val client = attempt(); client.answer(challenge())
        val box = java.util.Base64.getDecoder().decode(vector("box")); box[15] = (box[15].toInt() xor 1).toByte()
        assertThrows(Exception::class.java) { client.finish(mapOf("v" to "1", "proof" to vector("serverProof"),
            "box" to java.util.Base64.getEncoder().encodeToString(box))) }
    }
    @Test fun preservesLeadingZerosAndRejectsNonASCII() {
        assertTrue(CodePairingProtocol.validCode("000001"))
        for (code in listOf("12345", "1234567", "１２３４５６", "123 45", "abcdef")) assertFalse(CodePairingProtocol.validCode(code))
    }
}

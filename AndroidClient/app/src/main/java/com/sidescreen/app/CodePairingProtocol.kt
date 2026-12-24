package com.sidescreen.app

import java.math.BigInteger
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** SRP-6a, fixed RFC 5054 2048-bit group and SHA-256; the PIN never goes on the wire. */
internal class CodePairingProtocol(
    private val code: String,
    private val port: Int,
    private val pair: String,
    private val a: BigInteger = BigInteger(256, SecureRandom()).add(BigInteger.ONE),
    private val nonce: ByteArray = ByteArray(16).also { SecureRandom().nextBytes(it) },
) {
    private val publicA = G.modPow(a, N)
    private lateinit var key: ByteArray
    private lateinit var transcript: ByteArray
    private lateinit var clientProof: ByteArray
    init { require(validCode(code)); require(port in 1..65535); unhex(pair, 16) }
    val hello: Map<String, String> get() = mapOf("v" to "1", "A" to hex(pad(publicA)),
        "nonce" to hex(nonce), "port" to port.toString(), "pair" to pair)

    fun answer(response: Map<String, String>): Map<String, String> {
        require(response["v"] == "1" && response["port"] == port.toString() && response["pair"] == pair)
        val salt = unhex(response["s"], 32)
        val bBytes = unhex(response["B"], 256)
        val b = BigInteger(1, bBytes)
        require(b > BigInteger.ZERO && b < N)
        val sn = unhex(response["nonce"], 16)
        val x = BigInteger(1, sha(salt + sha("$IDENTITY:$code".toByteArray())))
        val u = BigInteger(1, sha(pad(publicA) + bBytes)); require(u != BigInteger.ZERO)
        val k = BigInteger(1, sha(pad(N) + pad(G)))
        val secret = b.subtract(k.multiply(G.modPow(x, N))).mod(N).modPow(a.add(u.multiply(x)), N)
        transcript = sha(IDENTITY.toByteArray() + byteArrayOf((port shr 8).toByte(), port.toByte()) +
            unhex(pair, 16) + salt + pad(publicA) + bBytes + nonce + sn)
        // HKDF-SHA256 extract + the single expansion block for a 32-byte key.
        key = hmac(hmac(transcript, pad(secret)), "SideScreen-code-key".toByteArray() + byteArrayOf(1))
        clientProof = hmac(key, "client".toByteArray() + transcript)
        return mapOf("v" to "1", "proof" to hex(clientProof))
    }

    fun finish(response: Map<String, String>): ByteArray {
        require(response["v"] == "1" && ::key.isInitialized)
        require(MessageDigest.isEqual(unhex(response["proof"], 32),
            hmac(key, "server".toByteArray() + transcript + clientProof)))
        val box = Base64.getDecoder().decode(response["box"] ?: error("Missing grant"))
        require(box.size in 28..4096)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, box.copyOf(12)))
        cipher.updateAAD(transcript)
        return cipher.doFinal(box.copyOfRange(12, box.size))
    }

    companion object {
        const val IDENTITY = "SideScreen-CodePairing-v1"
        private val N = BigInteger("AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B855F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773BCA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB694B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73", 16)
        private val G = BigInteger.valueOf(2)
        fun validCode(code: String) = code.length == 6 && code.all { it in '0'..'9' }
        fun hex(data: ByteArray) = data.joinToString("") { "%02x".format(it.toInt() and 255) }
        fun unhex(text: String?, size: Int): ByteArray {
            require(text != null && text.length == size * 2 && text.all { it in '0'..'9' || it in 'a'..'f' })
            return ByteArray(size) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
        }
        private fun pad(number: BigInteger): ByteArray {
            val raw = number.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
            require(raw.size <= 256)
            return ByteArray(256 - raw.size) + raw
        }
        private fun sha(data: ByteArray) = MessageDigest.getInstance("SHA-256").digest(data)
        private fun hmac(key: ByteArray, data: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
            init(SecretKeySpec(key, "HmacSHA256")); doFinal(data)
        }
    }
}

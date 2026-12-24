package com.sidescreen.app

import java.net.InetAddress
import java.security.MessageDigest

/** Public discovery metadata is a hint; the QR remains the source of authorization. */
internal data class LanServiceEndpoint(
    val id: String,
    val macName: String,
    val display: Int,
    val host: String,
    val port: Int,
    val pairingId: String,
    val codePort: Int? = null,
) {
    val label: String get() = "$macName · Display $display"

    fun matchesPairing(token: ByteArray, qrPort: Int): Boolean =
        token.size == 32 && port == qrPort && pairingId == pairingId(token)

    companion object {
        const val SERVICE_TYPE = "_sidescreen-lan._tcp."

        fun pairingId(token: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(token).take(16)
                .joinToString("") { "%02x".format(it.toInt() and 0xff) }

        fun parse(id: String, address: InetAddress?, port: Int, attributes: Map<String, ByteArray>): LanServiceEndpoint? {
            if (id.isBlank() || address == null || port !in 1..65535 ||
                address.isAnyLocalAddress || address.isLoopbackAddress || address.isMulticastAddress) return null
            fun text(key: String) = attributes[key]?.toString(Charsets.UTF_8)
            if (text("v") != "1") return null
            val display = text("display")?.toIntOrNull()?.takeIf { it in 1..16 } ?: return null
            val pair = text("pair")?.takeIf { it.matches(Regex("[0-9a-f]{32}")) } ?: return null
            val name = text("name")?.filterNot { it.isISOControl() }?.trim()?.take(80)
                ?.takeIf { it.isNotEmpty() } ?: return null
            val cp = text("cp")?.toIntOrNull()?.takeIf { it in 1..65535 }
            return LanServiceEndpoint(id, name, display, address.hostAddress ?: return null, port, pair, cp)
        }
    }
}

/** Reject late resolutions after a service disappeared or a scan was replaced. */
internal class LanServiceDirectory {
    private var revision = 0L
    private val live = mutableMapOf<String, Long>()
    private val endpoints = mutableMapOf<String, LanServiceEndpoint>()

    fun found(id: String): Long = (++revision).also { live[id] = it }
    fun resolved(id: String, version: Long, endpoint: LanServiceEndpoint) {
        if (live[id] == version) endpoints[id] = endpoint
    }
    fun lost(id: String) { live.remove(id); endpoints.remove(id) }
    fun clear() { live.clear(); endpoints.clear() }
    fun contains(id: String, version: Long) = live[id] == version
    fun snapshot(): List<LanServiceEndpoint> = endpoints.values.sortedWith(
        compareBy<LanServiceEndpoint> { it.macName.lowercase() }.thenBy { it.display }.thenBy { it.id },
    )
}

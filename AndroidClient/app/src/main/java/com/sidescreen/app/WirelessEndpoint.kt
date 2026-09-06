package com.sidescreen.app

internal object WirelessEndpoint {
    data class Parsed(
        val host: String,
        val port: Int,
    )

    fun parse(
        hostText: String,
        portText: String,
    ): Parsed? {
        val host = hostText.trim()
        val port = portText.trim().toIntOrNull()
        if (!isValidHost(host) || port == null || port !in 1..65535) return null
        return Parsed(host.removePrefix("[").removeSuffix("]"), port)
    }

    private fun isValidHost(host: String): Boolean {
        if (host.isEmpty() || host.length > 253 || host.any { it.isWhitespace() }) return false

        // IPv6 literals are accepted with or without URL-style brackets.
        val hasOpeningBracket = host.startsWith('[')
        val hasClosingBracket = host.endsWith(']')
        if (hasOpeningBracket != hasClosingBracket) return false
        val unwrapped = if (hasOpeningBracket) host.substring(1, host.length - 1) else host
        if (unwrapped.contains(':')) {
            return unwrapped.matches(Regex("[0-9A-Fa-f:]+")) &&
                unwrapped.count { it == ':' } >= 2
        }

        val ipv4Parts = host.split('.')
        if (ipv4Parts.size == 4 && ipv4Parts.all { it.all(Char::isDigit) }) {
            return ipv4Parts.all { part ->
                part.isNotEmpty() && (part.toIntOrNull() ?: -1) in 0..255
            }
        }

        // Also allow local DNS/mDNS names such as studio-mac.local.
        return host.split('.').all { label ->
            label.isNotEmpty() &&
                label.length <= 63 &&
                label.first().isLetterOrDigit() &&
                label.last().isLetterOrDigit() &&
                label.all { it.isLetterOrDigit() || it == '-' }
        }
    }
}

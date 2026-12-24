package com.sidescreen.app

import android.content.Context
import android.content.SharedPreferences
import android.util.Base64

class PairedHostStorage(context: Context) {
    private val prefs: SharedPreferences =
        context.getSharedPreferences("paired_host", Context.MODE_PRIVATE)

    data class Entry(val host: String, val port: Int, val token: ByteArray, val macName: String) {
        override fun equals(other: Any?): Boolean {
            if (other !is Entry) return false
            return host == other.host && port == other.port && macName == other.macName &&
                token.contentEquals(other.token)
        }

        override fun hashCode(): Int =
            ((host.hashCode() * 31 + port) * 31 + macName.hashCode()) * 31 + token.contentHashCode()
    }

    fun loadAll(): List<Entry> {
        val encoded = prefs.getString("paired_hosts_v2", null) ?: return listOfNotNull(load())
        return runCatching {
            val array = org.json.JSONArray(encoded)
            (0 until array.length()).mapNotNull { index ->
                runCatching {
                    val item = array.getJSONObject(index)
                    val token = Base64.decode(item.getString("token"), Base64.NO_WRAP or Base64.NO_PADDING)
                    require(token.size == 32)
                    require(item.getInt("port") in 1..65535)
                    Entry(item.getString("host"), item.getInt("port"), token, item.getString("name"))
                }.getOrNull()
            }
        }.getOrElse { listOfNotNull(load()) }
    }

    private fun writeAll(entries: List<Entry>) {
        val array = org.json.JSONArray()
        entries.forEach { entry -> array.put(org.json.JSONObject().put("host", entry.host).put("port", entry.port)
            .put("token", Base64.encodeToString(entry.token, Base64.NO_WRAP or Base64.NO_PADDING)).put("name", entry.macName)) }
        prefs.edit().putString("paired_hosts_v2", array.toString()).apply()
    }

    fun save(entry: Entry) {
        writeAll(rememberPairedHost(loadAll(), entry))
        prefs.edit()
            .putString("host", entry.host)
            .putInt("port", entry.port)
            .putString("token_b64", Base64.encodeToString(entry.token, Base64.NO_WRAP or Base64.NO_PADDING))
            .putString("mac_name", entry.macName)
            .apply()
    }

    fun load(): Entry? {
        val host = prefs.getString("host", null) ?: return null
        val port = prefs.getInt("port", -1).takeIf { it > 0 } ?: return null
        val tokenB64 = prefs.getString("token_b64", null) ?: return null
        val token =
            try {
                Base64.decode(tokenB64, Base64.NO_WRAP or Base64.NO_PADDING)
            } catch (e: IllegalArgumentException) {
                return null
            }
        if (token.size != 32) return null
        val macName = prefs.getString("mac_name", null) ?: "Mac"
        return Entry(host, port, token, macName)
    }

    fun clear() {
        val current = load()
        val remaining = loadAll().filterNot { current != null && it.token.contentEquals(current.token) && it.port == current.port }
        prefs.edit().clear().apply()
        writeAll(remaining)
        remaining.firstOrNull()?.let { save(it) }
    }
}

internal fun rememberPairedHost(entries: List<PairedHostStorage.Entry>, entry: PairedHostStorage.Entry) =
    listOf(entry) + entries.filterNot { it.token.contentEquals(entry.token) && it.port == entry.port }

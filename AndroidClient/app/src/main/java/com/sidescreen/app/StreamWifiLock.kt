package com.sidescreen.app

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.util.Log

/**
 * Keeps Wi-Fi out of power save while streaming wirelessly: a sleeping radio
 * delivers video in bursts. Android only applies the low-latency mode while the
 * app is in the foreground with the screen on, and drops it by itself otherwise.
 */
internal class StreamWifiLock(context: Context) {
    private val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
    private val lowLatency = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
    private val lock: WifiManager.WifiLock? =
        wifi?.createWifiLock(
            if (lowLatency) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else @Suppress("DEPRECATION") WifiManager.WIFI_MODE_FULL_HIGH_PERF,
            "SideScreen:stream",
        )?.apply { setReferenceCounted(false) }

    /** For the Mac's log: what was asked for, not proof the radio obeyed. */
    val mode: String
        get() = when {
            lock?.isHeld != true -> "off"
            lowLatency -> "low_latency"
            else -> "high_perf"
        }

    fun set(held: Boolean) {
        val lock = lock ?: return
        runCatching {
            if (held && !lock.isHeld) lock.acquire() else if (!held && lock.isHeld) lock.release()
        }.onFailure { Log.w("StreamWifiLock", "Wi-Fi lock change failed", it) }
    }
}

package com.sidescreen.app

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.net.Inet4Address

/** Foreground, bounded DNS-SD browsing. All state and UI callbacks use the main looper. */
internal class LanServiceBrowser(context: Context) {
    private val manager = context.applicationContext.getSystemService(NsdManager::class.java)
    private val handler = Handler(Looper.getMainLooper())
    private val directory = LanServiceDirectory()
    private var session: Session? = null
    // Old Android versions permit one resolve at a time, including across scans.
    private var resolving = false
    private val pending = ArrayDeque<Pending>()
    private data class Pending(val owner: Session, val info: NsdServiceInfo, val revision: Long)

    fun start(changed: (List<LanServiceEndpoint>, String) -> Unit) {
        stop()
        directory.clear()
        val current = Session(changed)
        session = current
        current.emit()
        try {
            if (manager == null) {
                current.message = "Local search is unavailable. You can still scan the Mac QR."
                current.emit()
                return
            }
            manager.discoverServices(LanServiceEndpoint.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, current)
            handler.postDelayed(current.timeout, 15_000)
        } catch (_: RuntimeException) {
            current.fail()
        }
    }

    fun stop() {
        session?.let {
            handler.removeCallbacks(it.timeout)
            it.stopDiscovery()
        }
        session = null
        pending.clear()
    }

    private inner class Session(val changed: (List<LanServiceEndpoint>, String) -> Unit) : NsdManager.DiscoveryListener {
        var message = "Searching for Macs on your local network…"
        private var started = false
        private var stopRequested = false
        private var stopRetries = 0
        val timeout = Runnable {
            if (session !== this) return@Runnable
            message = if (directory.snapshot().isEmpty())
                "No Macs found. Start SideScreen in Wireless mode on the same Wi-Fi, then search again or scan its QR."
            else "Choose your Mac below."
            emit()
        }

        fun emit() {
            if (session !== this) return
            val endpoints = directory.snapshot()
            val status = if (endpoints.isNotEmpty()) "Choose your Mac to pair with a code or QR." else message
            changed(endpoints, status)
        }
        fun fail() {
            stopDiscovery()
            message = "Couldn't search this network. Try again or scan the Mac QR."
            emit()
        }
        fun stopDiscovery() {
            stopRequested = true
            if (started) {
                started = false
                runCatching { manager?.stopServiceDiscovery(this) }
            }
        }

        override fun onDiscoveryStarted(type: String) { handler.post {
            started = true
            if (stopRequested || session !== this) stopDiscovery()
        } }
        override fun onDiscoveryStopped(type: String) { handler.post { started = false } }
        override fun onStartDiscoveryFailed(type: String, code: Int) { handler.post {
            runCatching { manager?.stopServiceDiscovery(this) }
            if (session === this) fail()
        } }
        override fun onStopDiscoveryFailed(type: String, code: Int) { handler.post {
            // A failed stop can still leave discovery registered with the OS.
            if (stopRetries++ == 0) runCatching { manager?.stopServiceDiscovery(this) }
        } }
        override fun onServiceFound(info: NsdServiceInfo) { handler.post {
            if (session !== this || stopRequested ||
                info.serviceType.trimEnd('.') != LanServiceEndpoint.SERVICE_TYPE.trimEnd('.')) return@post
            if (pending.size >= 32) return@post
            val revision = directory.found(info.serviceName)
            pending.addLast(Pending(this, info, revision))
            resolveNext()
        } }
        override fun onServiceLost(info: NsdServiceInfo) { handler.post {
            if (session !== this || stopRequested) return@post
            directory.lost(info.serviceName)
            emit()
        } }
    }

    @Suppress("DEPRECATION") // minSdk 26; resolutions are explicitly serialized.
    private fun resolveNext() {
        if (resolving) return
        while (pending.isNotEmpty()) {
            val next = pending.removeFirst()
            if (session !== next.owner || !directory.contains(next.info.serviceName, next.revision)) continue
            resolving = true
            try {
                manager?.resolveService(next.info, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(info: NsdServiceInfo, code: Int) { handler.post {
                        resolving = false
                        resolveNext()
                    } }
                    override fun onServiceResolved(info: NsdServiceInfo) { handler.post {
                        resolving = false
                        if (session === next.owner) {
                            val addresses = if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(info.host)
                            val address = addresses.firstOrNull { it is Inet4Address } ?: addresses.firstOrNull()
                            LanServiceEndpoint.parse(next.info.serviceName, address, info.port, info.attributes)?.let {
                                directory.resolved(next.info.serviceName, next.revision, it)
                                next.owner.emit()
                            }
                        }
                        resolveNext()
                    } }
                })
                return
            } catch (_: RuntimeException) {
                resolving = false
            }
        }
    }
}

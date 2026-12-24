package com.sidescreen.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Process
import android.media.MediaFormat
import org.json.JSONObject
import org.json.JSONArray
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.DataInputStream
import java.io.IOException
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicBoolean

/** Closing raw sockets interrupts blocked I/O without acquiring stream locks. */
internal fun closeStreamTransports(
    video: Socket?,
    control: Socket?,
    udp: java.net.DatagramSocket?,
    workers: List<ExecutorService>,
) {
    runCatching { udp?.close() }
    runCatching { control?.close() }
    runCatching { video?.close() }
    // Workers may be in blocking I/O or codec calls. The UI must never join them.
    workers.forEach { it.shutdownNow() }
}

class StreamClient(
    private val host: String,
    private val port: Int,
    private val context: Context? = null,
    private val renderWidth: Int = 0,
    private val renderHeight: Int = 0,
) {
    private var socket: Socket? = null
    private var inputStream: DataInputStream? = null
    private var outputStream: java.io.DataOutputStream? = null
    private var controlSocket: Socket? = null
    private var controlInputStream: DataInputStream? = null
    private var controlOutputStream: java.io.DataOutputStream? = null
    @Volatile private var isConnected = false
    private val closed = AtomicBoolean(false)
    @Volatile private var extensionReady = false
    @Volatile private var receiverFeedback = ReceiverFeedback()
    var wifiLockMode: () -> String = { "off" }
    @Volatile private var lastDecoderStatsAt = 0L
    private var lastTelemetryAt = 0L
    private val preferredMime by lazy { CodecCapabilities.preferredStreamMime(renderWidth, renderHeight) }
    @Volatile private var isControlConnected = false

    // Callback includes actual frame size (may differ from buffer.size due to pooling),
    // receive timestamp, and whether the frame can restart HEVC decoding.
    var onFrameReceived: ((ByteArray, Int, Long, Boolean) -> Unit)? = null

    // Tile mode (Mac "tileLayout"): each strip is its own stream and decoder.
    internal var onTileLayout: ((TileGeometry?) -> Unit)? = null
    internal var onTileFrameReceived: ((tile: Int, data: ByteArray, size: Int, timestamp: Long, isKeyframe: Boolean, group: TileFrameGroup?) -> Unit)? = null
    var onTileBroken: ((tile: Int) -> Unit)? = null
    var tileGroupCounts: () -> Pair<Int, Int> = { 0 to 0 }

    /** Published by the control thread, used only by the UDP thread. */
    @Volatile private var tileReassemblers: Array<UdpFrameReassembler>? = null
    @Volatile private var lastCountedTileGroup = 0L
    @Volatile private var tileGrouped = false
    private val tileRecoveryNs = LongArray(TileGeometry.SUPPORTED_TILES)
    private val tileRecoveryRetryPending = BooleanArray(TileGeometry.SUPPORTED_TILES)
    var onConnectionStatus: ((Boolean) -> Unit)? = null

    /** Valid once [onConnectionStatus] reported false. */
    @Volatile var endReason = StreamEnd.LINK_LOST
        private set

    /** Set for wireless streams only: adb closes a dead USB socket by itself. */
    @Volatile private var silence: SilenceDetector? = null
    var onDisplaySize: ((Int, Int, Int) -> Unit)? = null // width, height, rotation
    var onStats: ((Double, Double) -> Unit)? = null

    /** Invoked when the server confirms the stream codec (true = HEVC). */
    var onCodecSelected: ((Boolean) -> Unit)? = null

    /** Stream codec for sync-frame parsing. HEVC unless the server says otherwise. */
    @Volatile var streamCodecIsHevc = true
    @Volatile var streamBitDepth = 8
    var onBitDepthSelected: ((Int) -> Unit)? = null
    @Volatile private var requestedEightBit = false
        private set

    /** True once a MESSAGE_CODEC_SELECTED arrived — distinguishes new Macs from old. */
    @Volatile var codecNegotiated = false
        private set

    /**
     * Host-configured refresh rate (0 = old host / not received). Arrives
     * before the display config, so it is already set when the decoder is
     * initialized. Lets the client render at the host's target instead of
     * whatever the panel maxes out at.
     */
    @Volatile var targetFps: Int = 0
        private set

    /** Invoked when the host announces its configured fps. */
    var onTargetFps: ((Int) -> Unit)? = null

    private var diagFrameCount = 0L
    private val activeRateWindow =
        ActiveRateWindow(
            reportIntervalNs = 1_000_000_000L,
            idleResetNs = 500_000_000L,
        )
    private val keyframeRequestLock = Any()
    private var lastKeyframeRequestNs = 0L
    private var lastKeyframeReceivedNs = 0L

    // Buffer pooling to reduce GC pressure from per-frame allocations
    // At 60fps with ~100KB frames, this prevents ~6MB/s of allocations
    private val bufferPool = ArrayDeque<ByteArray>(8)
    private val poolLock = Any()

    /**
     * Acquire a buffer from pool or allocate new one if needed
     * @param minSize Minimum size required for the buffer
     */
    private fun acquireBuffer(minSize: Int): ByteArray {
        synchronized(poolLock) {
            val iterator = bufferPool.iterator()
            while (iterator.hasNext()) {
                val buffer = iterator.next()
                if (buffer.size >= minSize) {
                    iterator.remove()
                    return buffer
                }
            }
        }
        // No suitable buffer found, allocate new one
        return ByteArray(minSize)
    }

    /**
     * Release a buffer back to the pool for reuse
     * Called after decode completes via onFrameDecoded callback
     */
    fun releaseBuffer(buffer: ByteArray) {
        synchronized(poolLock) {
            // Full-Retina lossless IDRs may need a one-off buffer well above
            // 16 MiB. Accept them, but never retain those huge allocations in
            // the steady-state pool.
            if (buffer.size <= MAX_POOLED_BUFFER_SIZE && bufferPool.size < 8) {
                bufferPool.addLast(buffer)
            }
            // If pool is full, let buffer be GC'd
        }
    }

    // High-priority thread for touch events to minimize latency
    // Use THREAD_PRIORITY_DISPLAY instead of URGENT_DISPLAY to avoid starving system processes
    private val touchExecutor =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(
                {
                    // Use DISPLAY priority (less aggressive than URGENT_DISPLAY).
                    // ThreadFactory runs on the caller thread, so set Linux priority
                    // from inside the worker thread before processing touch writes.
                    try {
                        Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY)
                    } catch (_: Exception) {
                    }
                    runnable.run()
                },
                "TouchThread",
            ).apply {
                priority = Thread.MAX_PRIORITY
            }
        }
    private val touchDispatcher = touchExecutor.asCoroutineDispatcher()
    private val touchScope = CoroutineScope(touchDispatcher)
    private val udpExecutor =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(
                {
                    try {
                        Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY)
                    } catch (_: Exception) {
                    }
                    runnable.run()
                },
                "UdpVideoThread",
            ).apply {
                priority = Thread.MAX_PRIORITY
            }
        }
    private val udpDispatcher = udpExecutor.asCoroutineDispatcher()
    private val udpScope = CoroutineScope(udpDispatcher)
    private val networkScope = CoroutineScope(Dispatchers.IO)

    suspend fun connect() =
        withContext(Dispatchers.IO) {
            // Probe before opening TCP; capability lookup must not consume the
            // host's short legacy-client negotiation window.
            CodecCapabilities.hasMain10Hardware
            preferredMime
            try {
                socket =
                    Socket(host, port).apply {
                        tcpNoDelay = true
                    }
                inputStream = DataInputStream(java.io.BufferedInputStream(socket?.getInputStream(), 65536))
                outputStream = java.io.DataOutputStream(socket?.getOutputStream())
                streamCodecIsHevc = true
                codecNegotiated = false
                streamBitDepth = 8
                requestedEightBit = false
                extensionReady = false
                clearTileMode()
                receiverFeedback = ReceiverFeedback(); lastDecoderStatsAt = 0; lastTelemetryAt = 0
                outputStream?.writeByte(19) // payload-free extension opt-in; old hosts ignore
                advertiseMain10Support()
                targetFps = 0
                advertiseTargetFpsSupport() // MUST precede type 8, see below
                advertiseAvcOnlyIfNeeded() // MUST precede type 8: type 8 can trigger the server's early protocol finish
                advertiseRenderSizeSupport() // host requests the payload before type 8 can finish startup
                advertiseFrameMetadataSupport()
                isConnected = true
                activeRateWindow.reset()
                lastKeyframeReceivedNs = 0L
                synchronized(keyframeRequestLock) {
                    lastKeyframeRequestNs = 0L
                }

                diagLog("Connected to $host:$port")
                onConnectionStatus?.invoke(true)
                startControlConnection()

                receiveData()
            } catch (e: Exception) {
                Log.e(TAG, "❌ Connection error", e)
                disconnect()
            }
        }

    sealed class WirelessConnectError(msg: String) : Exception(msg) {
        object NetworkUnreachable : WirelessConnectError("Mac unreachable — check both on same WiFi")

        object TokenRejected : WirelessConnectError("Token rejected — re-pair required")

        object ProtocolError : WirelessConnectError("Connection error, please rescan QR")
    }

    /**
     * Wireless connect: opens TCP, performs auth handshake, then resumes the existing receive loop on success.
     * Throws WirelessConnectError on any failure.
     */
    suspend fun connectWireless(
        token: ByteArray,
        deviceName: String,
        connectTimeoutMs: Int = 5000,
    ) = withContext(Dispatchers.IO) {
        CodecCapabilities.hasMain10Hardware
        preferredMime
        Log.i(TAG, "connectWireless: trying $host:$port (device=$deviceName, token bytes=${token.size})")

        // Force the socket onto the active WiFi network. On some Android setups
        // (especially LG/Android 12), an app's default outbound socket may take
        // a route that silently drops LAN traffic; binding to the WIFI Network
        // explicitly avoids that.
        val s =
            try {
                val sock = Socket()
                synchronized(closed) {
                    if (closed.get()) throw IOException("Connection attempt cancelled")
                    // Register before connect/auth so disconnect can interrupt both.
                    socket = sock
                }
                sock.tcpNoDelay = true
                val wifiNetwork =
                    context?.let { ctx ->
                        val cm = ctx.getSystemService(ConnectivityManager::class.java)
                        cm.allNetworks.firstOrNull { net ->
                            val caps = cm.getNetworkCapabilities(net)
                            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true &&
                                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                        }
                    }
                if (wifiNetwork != null) {
                    Log.i(TAG, "connectWireless: binding socket to WiFi network $wifiNetwork")
                    wifiNetwork.bindSocket(sock)
                } else {
                    Log.w(TAG, "connectWireless: no WiFi network found, using default routing")
                }
                sock.connect(java.net.InetSocketAddress(host, port), connectTimeoutMs)
                // A host that accepts but never answers must not hang the handshake.
                sock.soTimeout = HANDSHAKE_TIMEOUT_MS
                sock
            } catch (e: java.net.SocketTimeoutException) {
                Log.e(TAG, "connectWireless: TCP connect timeout to $host:$port (${connectTimeoutMs}ms)")
                runCatching { socket?.close() }
                throw WirelessConnectError.NetworkUnreachable
            } catch (e: IOException) {
                Log.e(
                    TAG,
                    "connectWireless: TCP connect failed to $host:$port: ${e.javaClass.simpleName}: ${e.message}",
                )
                runCatching { socket?.close() }
                throw WirelessConnectError.NetworkUnreachable
            }
        Log.i(
            TAG,
            "connectWireless: TCP connected, sending handshake (${37 + deviceName.toByteArray().size} bytes)",
        )

        val request = AuthHandshake.encodeRequest(token, deviceName)
        try {
            s.getOutputStream().write(request)
            s.getOutputStream().flush()
        } catch (e: IOException) {
            try {
                s.close()
            } catch (_: IOException) {
            }
            throw WirelessConnectError.NetworkUnreachable
        }

        val responseBuf = ByteArray(5)
        var read = 0
        try {
            while (read < 5) {
                val r = s.getInputStream().read(responseBuf, read, 5 - read)
                if (r <= 0) break
                read += r
            }
        } catch (e: IOException) {
            try {
                s.close()
            } catch (_: IOException) {
            }
            throw WirelessConnectError.NetworkUnreachable
        }
        if (read != 5) {
            try {
                s.close()
            } catch (_: IOException) {
            }
            throw WirelessConnectError.ProtocolError
        }

        val status =
            AuthHandshake.parseResponse(responseBuf) ?: run {
                try {
                    s.close()
                } catch (_: IOException) {
                }
                throw WirelessConnectError.ProtocolError
            }
        Log.i(TAG, "connectWireless: handshake response status=$status")
        when (status) {
            AuthHandshake.ResponseStatus.OK -> {
                if (closed.get()) throw WirelessConnectError.NetworkUnreachable
                s.soTimeout = 0 // a still screen may send no video; pings watch the link instead
                silence = SilenceDetector(SILENT_PINGS_BEFORE_DEAD)
                inputStream = DataInputStream(java.io.BufferedInputStream(s.getInputStream(), 65536))
                outputStream = java.io.DataOutputStream(s.getOutputStream())
                streamCodecIsHevc = true
                codecNegotiated = false
                streamBitDepth = 8
                requestedEightBit = false
                extensionReady = false
                clearTileMode()
                receiverFeedback = ReceiverFeedback(); lastDecoderStatsAt = 0; lastTelemetryAt = 0
                outputStream?.writeByte(19) // payload-free extension opt-in; old hosts ignore
                advertiseMain10Support()
                targetFps = 0
                advertiseTargetFpsSupport() // MUST precede type 8, see below
                advertiseAvcOnlyIfNeeded() // MUST precede type 8: type 8 can trigger the server's early protocol finish
                advertiseRenderSizeSupport()
                advertiseFrameMetadataSupport()
                isConnected = true
                activeRateWindow.reset()
                diagLog("Wireless connected to $host:$port")
                onConnectionStatus?.invoke(true)
                startControlConnection(token, deviceName)
                startUdpVideo(token) // wireless only: video over UDP when the host supports it
                receiveData()
            }
            AuthHandshake.ResponseStatus.INVALID_TOKEN -> {
                try {
                    s.close()
                } catch (_: IOException) {
                }
                throw WirelessConnectError.TokenRejected
            }
            else -> {
                try {
                    s.close()
                } catch (_: IOException) {
                }
                throw WirelessConnectError.ProtocolError
            }
        }
    }

    private fun advertiseMain10Support() {
        // Final dimensions/rate are checked again before configuring the decoder.
        if (CodecCapabilities.main10Failed ||
            !CodecCapabilities.hasMain10Hardware) return
        outputStream?.let { out ->
            out.writeByte(MESSAGE_CLIENT_MAIN10)
            out.flush()
            diagLog("Advertised hardware HEVC Main10")
        }
    }

    fun requestEightBitFallback(reason: String) {
        if (streamBitDepth != 10 || requestedEightBit) return
        requestedEightBit = true
        CodecCapabilities.main10Failed = true
        diagLog("Requesting 8-bit fallback: $reason")
        networkScope.launch {
            outputStream?.let { out ->
                runCatching { synchronized(out) { out.writeByte(MESSAGE_CLIENT_NEEDS_EIGHT_BIT); out.flush() } }
            }
        }
    }

    private fun advertiseFrameMetadataSupport() {
        outputStream?.let { out ->
            out.writeByte(MESSAGE_CLIENT_SUPPORTS_FRAME_METADATA)
            out.flush()
            diagLog("Advertised frame metadata support")
        }
    }

    private fun advertiseAvcOnlyIfNeeded() {
        if (preferredMime == MediaFormat.MIMETYPE_VIDEO_HEVC) return
        outputStream?.let { out ->
            out.writeByte(MESSAGE_CLIENT_AVC_ONLY)
            out.flush()
            diagLog("Advertised AVC-only (no HEVC decoder on this device)")
        }
    }

    /**
     * Payload-free opt-in for MESSAGE_TARGET_FPS (same convention as types
     * 8/9 — old hosts consume one unknown byte safely). Must be sent before
     * type 8, which can trigger the host's early protocol finish.
     */
    private fun advertiseTargetFpsSupport() {
        outputStream?.let { out ->
            out.writeByte(MESSAGE_CLIENT_SUPPORTS_TARGET_FPS)
            out.flush()
            diagLog("Advertised target-fps support")
        }
    }

    /**
     * Payload-free capability first, so old hosts can safely ignore it. A new
     * host responds with MESSAGE_REQUEST_RENDER_SIZE before we send the 8-byte
     * dimensions.
     */
    private fun advertiseRenderSizeSupport() {
        if (renderWidth <= 0 || renderHeight <= 0) return
        outputStream?.let { out ->
            out.writeByte(MESSAGE_CLIENT_SUPPORTS_RENDER_SIZE)
            out.flush()
            diagLog("Advertised render-size support (${renderWidth}x$renderHeight)")
        }
    }

    private fun sendExtension(message: JSONObject) {
        if (!extensionReady) return
        val body = message.toString().toByteArray(Charsets.UTF_8)
        if (body.size !in 1..4096) return
        outputStream?.let { out -> synchronized(out) {
            out.write(StreamExtensionPacket.encode(message.toString())); out.flush()
        } }
    }

    fun reportPresentationStats(fps: Double, jitterMs: Double) {
        receiverFeedback.presentation(fps, jitterMs, System.nanoTime())
    }

    /**
     * How long a frame may wait for its last strip: the network wait, capped.
     * 120 ms cut frames shown with a strip missing from 10% to 1.8% over Wi-Fi
     * but added visible delay on late frames (2026-11-02); 60 ms splits that.
     */
    fun tileGateWaitMs(): Long = (tileReassemblers?.maxOfOrNull { it.deadlineMs } ?: 33L).coerceIn(33L, 60L)

    internal fun reportStages(stages: ReceiverStages) {
        receiverFeedback.stages(stages)
    }

    fun reportDecoderStats(fps: Double, ageMs: Double, pending: Int) {
        lastDecoderStatsAt = System.nanoTime()
        if (!extensionReady) return
        runCatching { touchExecutor.execute { publishReceiverFeedback(fps, ageMs, pending) } }
    }

    private fun publishReceiverFeedback(fps: Double, ageMs: Double, pending: Int) {
        if (!extensionReady) return
        val now = System.nanoTime()
        if (now - lastTelemetryAt < 750_000_000L) return
        lastTelemetryAt = now
        runCatching {
            val report = JSONObject().put("version", 1).put("kind", "telemetry")
                .put("decodedFps", fps).put("decodeAgeMs", ageMs).put("pending", pending)
                .put("transport", if (udpRunning) "udp" else "tcp")
                .put("wifiLock", wifiLockMode())
            receiverFeedback.snapshot(now).forEach { (key, value) -> report.put(key, value) }
            val (groupsComplete, groupsPartial) = tileGroupCounts()
            report.put("tileGroupsComplete", groupsComplete).put("tileGroupsPartial", groupsPartial)
            tileReassemblers?.maxOfOrNull { it.deadlineMs }?.let { report.put("udpDeadlineMs", it) }
            sendExtension(report)
        }
    }

    private fun sendRenderSize() {
        if (renderWidth <= 0 || renderHeight <= 0) return
        outputStream?.let { out ->
            synchronized(out) {
                out.writeByte(MESSAGE_CLIENT_RENDER_SIZE)
                out.writeInt(renderWidth)
                out.writeInt(renderHeight)
                out.flush()
            }
            diagLog("Reported renderer: ${renderWidth}x$renderHeight")
        }
    }

    private fun startControlConnection(
        token: ByteArray? = null,
        deviceName: String? = null,
    ) {
        // The control reader blocks for the lifetime of the connection but
        // carries only tiny pong messages. Keep it on the shared I/O pool so
        // the dedicated high-priority UDP worker remains available for video.
        networkScope.launch {
            try {
                val cp = controlPort()
                if (cp == port) return@launch

                val sock = Socket()
                synchronized(closed) {
                    if (closed.get()) {
                        sock.close()
                        return@launch
                    }
                    // Register before connect/auth so disconnect can interrupt both.
                    controlSocket = sock
                }
                sock.apply {
                    tcpNoDelay = true
                    runCatching { trafficClass = CONTROL_TRAFFIC_CLASS }
                    bindToWifiIfAvailable()
                    connect(java.net.InetSocketAddress(host, cp), CONTROL_CONNECT_TIMEOUT_MS)
                }

                if (token != null && deviceName != null) {
                    val request = AuthHandshake.encodeRequest(token, deviceName)
                    sock.getOutputStream().write(request)
                    sock.getOutputStream().flush()

                    val responseBuf = ByteArray(5)
                    var read = 0
                    val input = sock.getInputStream()
                    while (read < 5) {
                        val r = input.read(responseBuf, read, 5 - read)
                        if (r <= 0) break
                        read += r
                    }
                    val status = if (read == 5) AuthHandshake.parseResponse(responseBuf) else null
                    if (status != AuthHandshake.ResponseStatus.OK) {
                        try {
                            sock.close()
                        } catch (_: IOException) {
                        }
                        diagLog("Control auth failed: $status")
                        return@launch
                    }
                }

                controlInputStream = DataInputStream(java.io.BufferedInputStream(sock.getInputStream(), 4096))
                controlOutputStream = java.io.DataOutputStream(sock.getOutputStream())
                isControlConnected = true
                diagLog("Control connected to $host:$cp")
                receiveControlData()
            } catch (e: Exception) {
                isControlConnected = false
                diagLog("Control connection unavailable, using video socket fallback: ${e.javaClass.simpleName}: ${e.message}")
                try {
                    controlSocket?.close()
                } catch (_: Exception) {
                }
                controlSocket = null
                controlInputStream = null
                controlOutputStream = null
            }
        }
    }

    private fun Socket.bindToWifiIfAvailable() {
        val wifiNetwork =
            context?.let { ctx ->
                val cm = ctx.getSystemService(ConnectivityManager::class.java)
                cm.allNetworks.firstOrNull { net ->
                    val caps = cm.getNetworkCapabilities(net)
                    caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true &&
                        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                }
            }
        if (wifiNetwork != null) {
            wifiNetwork.bindSocket(this)
        }
    }

    private fun controlPort(): Int = if (port >= 65535) port else port + 1

    private fun receiveControlData() {
        val input = controlInputStream ?: return
        try {
            while (isConnected && isControlConnected) {
                when (input.readByte().toInt()) {
                    5 -> {
                        val buf = ByteArray(8)
                        input.readFully(buf)
                        handlePong(buf)
                    }
                    else -> {
                        // Control channel currently only expects pong replies.
                    }
                }
            }
        } catch (_: IOException) {
        } finally {
            isControlConnected = false
            try {
                controlInputStream?.close()
                controlOutputStream?.close()
                controlSocket?.close()
            } catch (_: Exception) {
            }
            controlInputStream = null
            controlOutputStream = null
            controlSocket = null
            diagLog("Control disconnected")
        }
    }

    private suspend fun receiveData() =
        withContext(Dispatchers.IO) {
            val input = inputStream ?: return@withContext

            try {
                while (isConnected) {
                    val type = input.readByte()
                    silence?.heard()

                    when (type.toInt()) {
                        MESSAGE_VIDEO_FRAME -> {
                            receiveVideoFrame(input, hasMetadata = false)
                        }

                        MESSAGE_VIDEO_FRAME_WITH_METADATA -> {
                            receiveVideoFrame(input, hasMetadata = true)
                        }

                        MESSAGE_TILE_FRAME -> {
                            receiveTileFrame(input)
                        }

                        1 -> { // Display size + rotation
                            val width = input.readInt()
                            val height = input.readInt()
                            val rotation = input.readInt()
                            diagLog("Display config: ${width}x$height @ $rotation°")
                            onDisplaySize?.invoke(width, height, rotation)
                        }

                        5 -> { // Pong response — measure round-trip latency
                            val buf = ByteArray(8)
                            input.readFully(buf)
                            handlePong(buf)
                        }

                        MESSAGE_BIT_DEPTH_SELECTED -> {
                            val depth = input.readUnsignedByte()
                            require(depth == 8 || depth == 10) { "Invalid bit depth $depth" }
                            streamBitDepth = depth
                            diagLog("Host selected $depth-bit SDR")
                            onBitDepthSelected?.invoke(depth)
                        }

                        MESSAGE_CODEC_SELECTED -> {
                            val codecId = input.readByte().toInt()
                            streamCodecIsHevc = codecId == 0
                            codecNegotiated = true
                            diagLog("Server selected codec: ${if (streamCodecIsHevc) "HEVC" else "H.264"}")
                            onCodecSelected?.invoke(streamCodecIsHevc)
                        }

                        MESSAGE_TARGET_FPS -> {
                            val fps = input.readUnsignedByte()
                            targetFps = fps
                            diagLog("Host target fps: $fps")
                            onTargetFps?.invoke(fps)
                        }

                        20 -> {
                            val message = JSONObject(StreamExtensionPacket.read(input))
                            if (message.optInt("version") == 1 && message.optString("kind") == "hello") {
                                extensionReady = true
                                val fps = message.optInt("fps", 60).coerceIn(1, 240)
                                val caps = JSONObject().put("version", 1).put("kind", "capabilities")
                                val prefs = context?.getSharedPreferences("stream-identity", Context.MODE_PRIVATE)
                                val id = prefs?.getString("id", null) ?: java.util.UUID.randomUUID().toString().also {
                                    prefs?.edit()?.putString("id", it)?.apply()
                                }
                                caps.put("deviceID", id).put("platform", "android").put("tiles", TileGeometry.SUPPORTED_TILES).put("tileSync", 1).put("tileTcp", 1)
                                val landscape = message.optInt("width", renderWidth) >= message.optInt("height", renderHeight)
                                val panelLong = maxOf(renderWidth, renderHeight)
                                val panelShort = minOf(renderWidth, renderHeight)
                                val probeWidth = if (landscape) panelLong else panelShort
                                val probeHeight = if (landscape) panelShort else panelLong
                                val limit = CodecCapabilities.maxStreamSize(preferredMime, probeWidth, probeHeight, fps)
                                if (limit != null) caps.put("decodeWidth", limit.first).put("decodeHeight", limit.second)
                                val table = JSONArray()
                                for (rate in listOf(30, 60, 120)) {
                                    val entry = CodecCapabilities.maxStreamSize(preferredMime, probeWidth, probeHeight, rate)
                                    if (entry != null) table.put(JSONObject().put("fps", rate).put("width", entry.first).put("height", entry.second))
                                }
                                caps.put("declaredLimits", table)
                                sendExtension(caps)
                            } else if (message.optInt("version") == 1 && message.optString("kind") == "tileLayout") {
                                applyTileLayout(message)
                            }
                        }

                        MESSAGE_REQUEST_RENDER_SIZE -> {
                            diagLog("Host requested renderer dimensions")
                            sendRenderSize()
                        }

                        else -> {
                            Log.e(
                                TAG,
                                "Unknown message type: ${type.toInt()}, stream may be misaligned — disconnecting",
                            )
                            break
                        }
                    }
                }
            } catch (e: IOException) {
                if (e is java.io.EOFException) endReason = StreamEnd.HOST_CLOSED
                if (isConnected) {
                    Log.e(TAG, "❌ Read error", e)
                    diagLog("Stream ended: $endReason (${e.javaClass.simpleName}: ${e.message})")
                }
            } finally {
                disconnect()
            }
        }

    fun sendTouch(
        x: Float,
        y: Float,
        action: Int,
        pointerCount: Int = 1,
        x2: Float = 0f,
        y2: Float = 0f,
    ) {
        if (!isConnected) return

        touchScope.launch {
            try {
                (controlOutputStream ?: outputStream)?.let { out ->
                    val count = pointerCount.coerceIn(1, 2)
                    val size = 6 + count * 8 // 1 type + 1 count + N*(4x+4y) + 4 action
                    val buffer = ByteBuffer.allocate(size).order(ByteOrder.LITTLE_ENDIAN)
                    buffer.put(2.toByte())
                    buffer.put(count.toByte())
                    buffer.putFloat(x)
                    buffer.putFloat(y)
                    if (count == 2) {
                        buffer.putFloat(x2)
                        buffer.putFloat(y2)
                    }
                    buffer.putInt(action)
                    out.write(buffer.array())
                    out.flush()
                }
            } catch (_: Exception) {
                isControlConnected = false
            }
        }
    }

    // Callback for latency measurement (round-trip ping/pong)
    var onLatencyMeasured: ((Double) -> Unit)? = null

    // MARK: UDP video transport (wireless only)
    //
    // TCP over WiFi head-of-line blocks: one lost segment delays every later
    // frame by ≥1 RTT. Video is loss-tolerant (gap → keyframe request), so on
    // wireless the frames arrive as UDP datagrams instead and losses are
    // simply dropped. Self-negotiating: we send an authenticated hello
    // ("SSUD" + token) to hostPort+2; old hosts have no listener there and
    // video keeps flowing over TCP untouched.
    //
    // Datagram layout: [frameId u32 BE][fragIdx u16 BE][fragCount u16 BE]
    //                  [flags u8: bit0=keyframe][reserved u8][payload ≤1200]
    private var udpSocket: java.net.DatagramSocket? = null

    @Volatile private var udpRunning = false

    /** UDP thread only. The Mac sends video over UDP once it has our hello. */
    private var udpVideoSeen = false

    private fun udpVideoPort(): Int = if (port >= 65534) port else port + 2

    private fun startUdpVideo(token: ByteArray) {
        if (udpRunning) return
        udpRunning = true
        // Datagram receive/reassembly is the latency-critical wireless path.
        // A shared Dispatchers.IO worker can be descheduled during a burst,
        // overflow the socket buffer, and turn one scheduling pause into a
        // missing inter-frame reference plus a visible keyframe recovery gap.
        udpScope.launch {
            try {
                // While the control connection lives, nothing else notices that
                // this path died: the Mac keeps sending and the picture freezes
                // until the user reconnects. So a failed socket is replaced.
                val alive =
                    keepSessionRunning(
                        backoff = RetryBackoff(),
                        maxFailures = MAX_UDP_REOPENS,
                        isWanted = { udpRunning && isConnected },
                        onFailure = { error, retryInMs ->
                            diagLog("UDP video failed (${error.javaClass.simpleName}: ${error.message}) — reopening in ${retryInMs}ms")
                        },
                        session = { runUdpVideoSession(token) },
                    )
                if (!alive && udpVideoSeen) {
                    // The Mac has moved the video to UDP, so TCP carries none.
                    diagLog("Stream ended: UDP video could not be reopened")
                    disconnect()
                } else if (!alive) {
                    diagLog("UDP video unavailable — staying on TCP")
                }
            } finally {
                udpRunning = false
                diagLog("UDP video ended")
            }
        }
    }

    /**
     * One socket's lifetime: a new source port makes the Mac switch over and
     * send fresh keyframes. Returns once the stream has ended, throws when the
     * socket or a frame's delivery failed.
     */
    private fun runUdpVideoSession(token: ByteArray) {
        java.net.DatagramSocket().use { activeSocket ->
            activeSocket.bindDatagramToWifiIfAvailable()
            activeSocket.soTimeout = 2000
            runCatching {
                activeSocket.receiveBufferSize = UDP_RECEIVE_BUFFER_SIZE
                diagLog("UDP receive buffer: ${activeSocket.receiveBufferSize} bytes")
            }.onFailure {
                diagLog("Unable to enlarge UDP receive buffer: ${it.message}")
            }
            synchronized(closed) {
                if (closed.get()) return
                udpSocket = activeSocket
            }
            diagLog("UDP receive worker: ${Thread.currentThread().name}")

            val hello = ByteArray(4 + 32)
            UDP_HELLO_MAGIC.copyInto(hello, 0)
            token.copyInto(hello, 4)
            val helloPacket =
                java.net.DatagramPacket(
                    hello,
                    hello.size,
                    java.net.InetSocketAddress(host, udpVideoPort()),
                )
            activeSocket.send(helloPacket)
            diagLog("UDP hello sent to $host:${udpVideoPort()}")

            udpReceiveLoop(activeSocket, helloPacket)
        }
    }

    private fun java.net.DatagramSocket.bindDatagramToWifiIfAvailable() {
        val wifiNetwork =
            context?.let { ctx ->
                val cm = ctx.getSystemService(ConnectivityManager::class.java)
                cm.allNetworks.firstOrNull { net ->
                    val caps = cm.getNetworkCapabilities(net)
                    caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
                }
            }
        wifiNetwork?.bindSocket(this)
    }

    private fun applyTileLayout(message: JSONObject) {
        if (message.optBoolean("off")) {
            diagLog("Tile mode off — back to full frames")
            clearTileMode()
            requestKeyframe(force = true, reason = "tile mode ended")
            return
        }
        val raw = message.optJSONArray("strips") ?: return
        val strips = (0 until raw.length()).mapNotNull { i ->
            raw.optJSONObject(i)?.let { it.optInt("y", -1) to it.optInt("h", -1) }
        }
        val geometry = TileGeometry.of(message.optInt("width"), message.optInt("height"), strips)
        if (geometry == null) {
            diagLog("Ignoring invalid tile layout: $message")
            return
        }
        synchronized(tileRecoveryNs) { tileRecoveryNs.fill(0L); tileRecoveryRetryPending.fill(false) }
        tileGrouped = message.optInt("sync") == 1
        lastCountedTileGroup = 0L
        tileReassemblers =
            Array(geometry.strips.size) { tile ->
                UdpFrameReassembler(
                    acquireBuffer = ::acquireBuffer,
                    releaseBuffer = ::releaseBuffer,
                    onFrame = { frame -> deliverTileFrame(tile, frame.buffer, frame.size, frame.isKeyframe) },
                    onLoss = { reason -> requestTileKeyframe(tile, "strip $tile: $reason") },
                    onPacket = { receiverFeedback.packet() },
                    onAssembly = { id, age -> receiverFeedback.assembled(id, age) },
                    onLossReport = { missing -> receiverFeedback.loss(missing) },
                    onLossKind = { kind -> receiverFeedback.lossKind(kind) },
                    onLateFragment = { receiverFeedback.lateFragment() },
                    payloadSize = UDP_PAYLOAD_SIZE,
                    maxFrameSize = MAX_FRAME_SIZE,
                )
            }
        diagLog("Tile mode on: ${geometry.strips.size} strips ${geometry.strips.joinToString("/") { "${it.height}" }} of ${geometry.width}x${geometry.height}")
        onTileLayout?.invoke(geometry)
    }

    /** A complete strip access unit, from a UDP reassembler or a TCP message. */
    private fun deliverTileFrame(
        tile: Int,
        buffer: ByteArray,
        frameSize: Int,
        isKeyframe: Boolean,
    ) {
        val grouped = tileGrouped
        val group = if (grouped) TileFrameGroup.strip(buffer, frameSize) else null
        val size = if (group != null) frameSize - TileFrameGroup.PREFIX_SIZE else frameSize
        val callback = onTileFrameReceived
        if (callback != null && (!grouped || group != null)) {
            callback.invoke(tile, buffer, size, System.nanoTime(), isKeyframe, group)
        } else {
            releaseBuffer(buffer)
        }
        // Strips of one captured frame count as one frame.
        val newFrame = group == null || group.id > lastCountedTileGroup
        if (group != null && newFrame) lastCountedTileGroup = group.id
        updateStats(size, countFrame = newFrame)
    }

    private fun receiveTileFrame(input: DataInputStream) {
        val header = TileTcpFrameHeader.read(input, MAX_FRAME_SIZE)
        val buffer = acquireBuffer(header.size)
        input.readFully(buffer, 0, header.size)
        // The layout comes first on this same stream, so a strip outside it is stale.
        if (header.tile in 0 until (tileReassemblers?.size ?: 0)) {
            deliverTileFrame(header.tile, buffer, header.size, header.isKeyframe)
        } else {
            releaseBuffer(buffer)
        }
    }

    private fun clearTileMode() {
        if (tileReassemblers == null) return
        tileReassemblers = null
        onTileLayout?.invoke(null)
    }

    /** One strip lost its reference chain: ask for that strip's IDR only. */
    fun requestTileKeyframe(
        tile: Int,
        reason: String,
    ) {
        if (tile !in tileRecoveryNs.indices) return
        onTileBroken?.invoke(tile)
        val now = System.nanoTime()
        val retryAfterMs =
            synchronized(tileRecoveryNs) {
                val waitNs = TILE_RECOVERY_INTERVAL_NS - (now - tileRecoveryNs[tile])
                if (waitNs > 0) {
                    // Throttled: retry once the window passes instead of dropping
                    // the request — a strip waiting for an IDR on a still screen
                    // would otherwise never recover.
                    if (tileRecoveryRetryPending[tile]) return
                    tileRecoveryRetryPending[tile] = true
                    waitNs / 1_000_000L + 1
                } else {
                    tileRecoveryNs[tile] = now
                    0L
                }
            }
        if (retryAfterMs > 0) {
            touchScope.launch {
                kotlinx.coroutines.delay(retryAfterMs)
                synchronized(tileRecoveryNs) { tileRecoveryRetryPending[tile] = false }
                if (tileReassemblers != null) requestTileKeyframe(tile, "$reason (retry)")
            }
            return
        }
        diagLog("Requesting strip keyframe: $reason")
        runCatching {
            touchExecutor.execute {
                sendExtension(JSONObject().put("version", 1).put("kind", "tileKeyframe").put("tile", tile))
            }
        }
    }

    private fun udpReceiveLoop(
        socket: java.net.DatagramSocket,
        helloPacket: java.net.DatagramPacket,
    ) {
        val datagram = ByteArray(1500)
        val packet = java.net.DatagramPacket(datagram, datagram.size)
        var lastHelloNs = System.nanoTime()
        var lastExpireNs = lastHelloNs

        val reassembler =
            UdpFrameReassembler(
                acquireBuffer = ::acquireBuffer,
                releaseBuffer = ::releaseBuffer,
                onFrame = { frame ->
                    val receiveTimestamp = System.nanoTime()
                    checkKeyframeFreshness(receiveTimestamp, frame.isKeyframe)
                    val callback = onFrameReceived
                    if (callback != null) {
                        callback.invoke(
                            frame.buffer,
                            frame.size,
                            receiveTimestamp,
                            frame.isKeyframe,
                        )
                    } else {
                        releaseBuffer(frame.buffer)
                    }
                    updateStats(frame.size)
                },
                onLoss = { reason ->
                    diagLog(reason)
                    requestKeyframe(reason = reason)
                },
                onPacket = { receiverFeedback.packet() },
                onAssembly = { id, age -> receiverFeedback.assembled(id, age) },
                onLossReport = { missing -> receiverFeedback.loss(missing) },
                onLossKind = { kind -> receiverFeedback.lossKind(kind) },
                onLateFragment = { receiverFeedback.lateFragment() },
                payloadSize = UDP_PAYLOAD_SIZE,
                maxFrameSize = MAX_FRAME_SIZE,
            )

        try {
            while (udpRunning && isConnected) {
                // Re-hello every ~2s: keepalive for the host's flow table, and
                // recovery if our source port changed after a network blip.
                val now = System.nanoTime()
                if (now - lastHelloNs > 2_000_000_000L) {
                    try {
                        socket.send(helloPacket)
                    } catch (_: Exception) {
                    }
                    lastHelloNs = now
                }

                try {
                    // DatagramPacket.receive() overwrites packet.length with the
                    // received datagram size. Restore full capacity before reuse.
                    packet.length = datagram.size
                    val nowNs = System.nanoTime()
                    var timeout = reassembler.receiveTimeoutMs(nowNs)
                    tileReassemblers?.forEach { timeout = minOf(timeout, it.receiveTimeoutMs(nowNs)) }
                    if (socket.soTimeout != timeout) socket.soTimeout = timeout
                    socket.receive(packet)
                } catch (_: java.net.SocketTimeoutException) {
                    val nowNs = System.nanoTime()
                    lastExpireNs = nowNs
                    reassembler.expire(nowNs)
                    tileReassemblers?.forEach { it.expire(nowNs) }
                    continue
                }

                udpVideoSeen = true
                silence?.heard()
                val tiles = tileReassemblers
                val packetNs = System.nanoTime()
                if (packet.length > 10 && datagram[8].toInt() and TILE_FLAG != 0) {
                    // Strip datagram: the reserved byte carries the strip index.
                    tiles?.getOrNull(datagram[9].toInt() and 0xFF)?.acceptPacket(datagram, packet.length, packetNs)
                } else if (tiles == null) {
                    reassembler.acceptPacket(datagram, packet.length, packetNs)
                }
                // Deadlines must also run while packets keep arriving. Only the
                // socket timeout used to run them, and one busy strip kept the
                // socket from ever timing out: another strip's incomplete IDR
                // then waited forever and that strip froze for good.
                if (packetNs - lastExpireNs >= EXPIRE_CHECK_INTERVAL_NS) {
                    lastExpireNs = packetNs
                    reassembler.expire(packetNs)
                    tiles?.forEach { it.expire(packetNs) }
                }
            }
        } finally {
            reassembler.close()
        }
    }

    /**
     * Ask the host to send an IDR/sync frame.
     *
     * All requests share a backpressure guard. Forced requests use a shorter
     * interval for startup and hard decoder recovery, but may not bypass the
     * guard entirely and create an IDR storm.
     */
    fun requestKeyframe(
        force: Boolean = false,
        reason: String = "client request",
    ) {
        if (!isConnected) return
        val now = System.nanoTime()
        val shouldSend =
            synchronized(keyframeRequestLock) {
                val throttle =
                    if (force) FORCE_KEYFRAME_REQUEST_INTERVAL_NS else KEYFRAME_REQUEST_INTERVAL_NS
                if (
                    lastKeyframeRequestNs > 0L &&
                    now - lastKeyframeRequestNs < throttle
                ) {
                    false
                } else {
                    lastKeyframeRequestNs = now
                    true
                }
            }
        if (!shouldSend) return

        val flags = if (force) KEYFRAME_REQUEST_FLAG_FORCE else 0
        diagLog("Requesting keyframe: reason=$reason, force=$force")
        touchScope.launch {
            try {
                (controlOutputStream ?: outputStream)?.let { out ->
                    out.write(byteArrayOf(MESSAGE_KEYFRAME_REQUEST.toByte(), flags.toByte()))
                    out.flush()
                }
            } catch (_: Exception) {
                isControlConnected = false
            }
        }
    }

    /**
     * Send a ping to measure round-trip latency through the USB connection
     */
    fun sendPing() {
        if (!isConnected) return
        // Checked here, not in the send below: a dead link can block that write.
        if (silence?.tick() == true) {
            diagLog("Stream ended: nothing from the Mac for $SILENT_PINGS_BEFORE_DEAD pings")
            disconnect()
            return
        }
        touchScope.launch {
            if (System.nanoTime() - lastDecoderStatsAt >= 2_000_000_000L) {
                publishReceiverFeedback(0.0, 0.0, 0)
            }
            try {
                (controlOutputStream ?: outputStream)?.let { out ->
                    val buffer = ByteBuffer.allocate(9).order(ByteOrder.LITTLE_ENDIAN)
                    buffer.put(4.toByte()) // Type 4: ping
                    buffer.putLong(System.nanoTime())
                    out.write(buffer.array())
                    out.flush()
                }
            } catch (_: Exception) {
                isControlConnected = false
            }
        }
    }

    private fun handlePong(timestampBytes: ByteArray) {
        silence?.heard()
        val sentTime = ByteBuffer.wrap(timestampBytes).order(ByteOrder.LITTLE_ENDIAN).long
        val rttMs = (System.nanoTime() - sentTime) / 1_000_000.0
        receiverFeedback.ping(rttMs)
        onLatencyMeasured?.invoke(rttMs)
    }

    private fun updateStats(bytes: Int, countFrame: Boolean = true) {
        activeRateWindow.record(bytes, System.nanoTime(), countFrame)?.let { sample ->
            onStats?.invoke(sample.fps, sample.mbps)
        }
    }

    private fun receiveVideoFrame(
        input: DataInputStream,
        hasMetadata: Boolean,
    ) {
        val frameSize = input.readInt()

        if (frameSize <= 0 || frameSize > MAX_FRAME_SIZE) {
            throw IOException("Invalid frame size: $frameSize")
        }

        var isKeyframe = false
        if (hasMetadata) {
            val flags = input.readUnsignedByte()
            input.readLong() // Host capture timestamp; clocks are not comparable with Android.
            isKeyframe = (flags and FRAME_FLAG_KEYFRAME) != 0
        }

        val frameData = acquireBuffer(frameSize)
        input.readFully(frameData, 0, frameSize)

        if (!hasMetadata && !isKeyframe) {
            isKeyframe = isSyncFrame(frameData, frameSize, streamCodecIsHevc)
        }

        // Capture timestamp after full frame received for accurate age tracking.
        val receiveTimestamp = System.nanoTime()
        checkKeyframeFreshness(receiveTimestamp, isKeyframe)
        diagFrameCount++
        if (diagFrameCount == 1L) {
            diagLog(
                "First video frame: size=$frameSize, keyframe=$isKeyframe, " +
                    "metadata=$hasMetadata, callback=${onFrameReceived != null}",
            )
        }
        if (diagFrameCount % 60L == 0L) {
            diagLog("Frames received: $diagFrameCount")
        }

        val callback = onFrameReceived
        if (callback != null) {
            callback.invoke(frameData, frameSize, receiveTimestamp, isKeyframe)
        } else {
            releaseBuffer(frameData)
        }
        updateStats(frameSize)
    }

    private fun checkKeyframeFreshness(
        receiveTimestamp: Long,
        isKeyframe: Boolean,
    ) {
        if (isKeyframe) {
            lastKeyframeReceivedNs = receiveTimestamp
            return
        }

        val lastKeyframeNs = lastKeyframeReceivedNs
        if (lastKeyframeNs <= 0L) return

        val keyframeAgeNs = receiveTimestamp - lastKeyframeNs
        if (keyframeAgeNs > KEYFRAME_STALE_INTERVAL_NS) {
            requestKeyframe(
                reason = "last keyframe ${keyframeAgeNs / 1_000_000L}ms ago",
            )
        }
    }

    fun disconnect() {
        // The receive loop and UI can both end the same session.
        if (!closed.compareAndSet(false, true)) return
        isConnected = false
        cleanup()
        onConnectionStatus?.invoke(false)
        Log.d(TAG, "Disconnected")
    }

    private fun cleanup() {
        activeRateWindow.reset()
        udpRunning = false
        isControlConnected = false
        // Close sockets directly: closing a buffered input stream first can
        // wait for its reader's lock while that reader is blocked in read().
        // Socket.close unblocks both reads and writes and closes its streams.
        synchronized(closed) {
            closeStreamTransports(socket, controlSocket, udpSocket, listOf(udpExecutor, touchExecutor))
        }
        networkScope.cancel()
        udpScope.cancel()
        touchScope.cancel()
        udpSocket = null
        controlOutputStream = null
        controlInputStream = null
        controlSocket = null
        outputStream = null
        inputStream = null
        socket = null
    }

    private fun diagLog(msg: String) = DiagLog.log("SC", msg)

    companion object {
        private const val TAG = "StreamClient"
        private const val CONTROL_CONNECT_TIMEOUT_MS = 800
        private const val HANDSHAKE_TIMEOUT_MS = 5000

        /** About 5 s at the 250 ms ping interval: longer than a normal Wi-Fi roam. */
        private const val SILENT_PINGS_BEFORE_DEAD = 20

        /** Failures in a row before giving up on UDP; the waits add up to about 6 s. */
        private const val MAX_UDP_REOPENS = 5
        // DSCP CS5 where the Android/network stack permits it. This matches
        // the host's .signaling service class so touch and RTT packets can use
        // the Wi-Fi control queue instead of waiting behind video datagrams.
        private const val CONTROL_TRAFFIC_CLASS = 0xA0
        // Sanity bound for a single encoded frame. Generous on purpose: when a
        // host briefly over-provisions bitrate, an oversized keyframe used to
        // exceed the old 5MB bound and throw → disconnect → black screen. 16MB
        // still catches genuine stream misalignment (the real failure this
        // guards against) without turning big-but-valid frames into an outage.
        private const val MAX_FRAME_SIZE = 64 * 1024 * 1024
        private const val MAX_POOLED_BUFFER_SIZE = 16 * 1024 * 1024
        private const val KEYFRAME_REQUEST_INTERVAL_NS = 1_500_000_000L
        private const val FORCE_KEYFRAME_REQUEST_INTERVAL_NS = 750_000_000L
        private const val KEYFRAME_STALE_INTERVAL_NS = 8_000_000_000L
        private const val MESSAGE_VIDEO_FRAME = 0
        private const val MESSAGE_VIDEO_FRAME_WITH_METADATA = 6
        private const val MESSAGE_KEYFRAME_REQUEST = 7
        private const val MESSAGE_CLIENT_SUPPORTS_FRAME_METADATA = 8
        private const val MESSAGE_CLIENT_AVC_ONLY = 9
        private const val MESSAGE_CODEC_SELECTED = 10
        private const val MESSAGE_TARGET_FPS = 11
        private const val MESSAGE_CLIENT_SUPPORTS_TARGET_FPS = 12
        private const val MESSAGE_CLIENT_SUPPORTS_RENDER_SIZE = 13
        private const val MESSAGE_REQUEST_RENDER_SIZE = 14
        private const val MESSAGE_CLIENT_RENDER_SIZE = 15
        private const val MESSAGE_CLIENT_MAIN10 = 16
        private const val MESSAGE_BIT_DEPTH_SELECTED = 17
        private const val MESSAGE_CLIENT_NEEDS_EIGHT_BIT = 18
        private const val MESSAGE_TILE_FRAME = 21
        private val UDP_HELLO_MAGIC = "SSUD".toByteArray()
        private const val TILE_FLAG = 2
        private const val TILE_RECOVERY_INTERVAL_NS = 250_000_000L
        private const val EXPIRE_CHECK_INTERVAL_NS = 5_000_000L
        private const val UDP_PAYLOAD_SIZE = 1200
        private const val UDP_RECEIVE_BUFFER_SIZE = 8 * 1024 * 1024
        private const val FRAME_FLAG_KEYFRAME = 1
        private const val KEYFRAME_REQUEST_FLAG_FORCE = 1

        /**
         * Codec-aware sync-frame (keyframe) detection on the legacy
         * MESSAGE_VIDEO_FRAME path. HEVC: IRAP NAL types 16..21 from
         * (header and 0x7E) shr 1. H.264: IDR slice, (header and 0x1F) == 5.
         * Internal (not private) so unit tests can exercise both branches.
         */
        internal fun isSyncFrame(
            data: ByteArray,
            size: Int,
            isHevc: Boolean,
        ): Boolean {
            var i = 0
            while (i + 5 < size) {
                var start = -1
                var startCodeLength = 0

                while (i + 3 < size) {
                    if (data[i] == 0.toByte() && data[i + 1] == 0.toByte()) {
                        if (data[i + 2] == 1.toByte()) {
                            start = i
                            startCodeLength = 3
                            break
                        }
                        if (i + 3 < size && data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte()) {
                            start = i
                            startCodeLength = 4
                            break
                        }
                    }
                    i++
                }

                if (start < 0) return false

                val nalStart = start + startCodeLength
                if (nalStart + 1 >= size) return false

                val header = data[nalStart].toInt()
                val isSync =
                    if (isHevc) {
                        ((header and 0x7E) shr 1) in 16..21
                    } else {
                        (header and 0x1F) == 5
                    }
                if (isSync) {
                    return true
                }

                i = nalStart + 2
            }
            return false
        }
    }
}

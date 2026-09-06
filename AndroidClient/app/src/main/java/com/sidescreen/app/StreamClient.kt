package com.sidescreen.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Process
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.DataInputStream
import java.io.IOException
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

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
    private var isConnected = false
    @Volatile private var isControlConnected = false

    // Callback includes actual frame size (may differ from buffer.size due to pooling),
    // receive timestamp, and whether the frame can restart HEVC decoding.
    var onFrameReceived: ((ByteArray, Int, Long, Boolean) -> Unit)? = null
    var onConnectionStatus: ((Boolean) -> Unit)? = null
    var onDisplaySize: ((Int, Int, Int) -> Unit)? = null // width, height, rotation
    var onStats: ((Double, Double) -> Unit)? = null

    /** Invoked when the server confirms the stream codec (true = HEVC). */
    var onCodecSelected: ((Boolean) -> Unit)? = null

    /** Stream codec for sync-frame parsing. HEVC unless the server says otherwise. */
    @Volatile var streamCodecIsHevc = true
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
            try {
                socket =
                    Socket(host, port).apply {
                        tcpNoDelay = true
                    }
                inputStream = DataInputStream(java.io.BufferedInputStream(socket?.getInputStream(), 65536))
                outputStream = java.io.DataOutputStream(socket?.getOutputStream())
                streamCodecIsHevc = true
                codecNegotiated = false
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
                onConnectionStatus?.invoke(false)
                cleanup()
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
    ) = withContext(Dispatchers.IO) {
        Log.i(TAG, "connectWireless: trying $host:$port (device=$deviceName, token bytes=${token.size})")

        // Force the socket onto the active WiFi network. On some Android setups
        // (especially LG/Android 12), an app's default outbound socket may take
        // a route that silently drops LAN traffic; binding to the WIFI Network
        // explicitly avoids that.
        val s =
            try {
                val sock = Socket()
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
                sock.connect(java.net.InetSocketAddress(host, port), 5000)
                sock
            } catch (e: java.net.SocketTimeoutException) {
                Log.e(TAG, "connectWireless: TCP connect timeout to $host:$port (5s)")
                throw WirelessConnectError.NetworkUnreachable
            } catch (e: IOException) {
                Log.e(
                    TAG,
                    "connectWireless: TCP connect failed to $host:$port: ${e.javaClass.simpleName}: ${e.message}",
                )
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
                socket = s
                inputStream = DataInputStream(java.io.BufferedInputStream(s.getInputStream(), 65536))
                outputStream = java.io.DataOutputStream(s.getOutputStream())
                streamCodecIsHevc = true
                codecNegotiated = false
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

    private fun advertiseFrameMetadataSupport() {
        outputStream?.let { out ->
            out.writeByte(MESSAGE_CLIENT_SUPPORTS_FRAME_METADATA)
            out.flush()
            diagLog("Advertised frame metadata support")
        }
    }

    private fun advertiseAvcOnlyIfNeeded() {
        if (CodecCapabilities.hasHevcDecoder) return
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

                val sock =
                    Socket().apply {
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

                controlSocket = sock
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

                    when (type.toInt()) {
                        MESSAGE_VIDEO_FRAME -> {
                            receiveVideoFrame(input, hasMetadata = false)
                        }

                        MESSAGE_VIDEO_FRAME_WITH_METADATA -> {
                            receiveVideoFrame(input, hasMetadata = true)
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
                if (isConnected) {
                    Log.e(TAG, "❌ Read error", e)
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

    private fun udpVideoPort(): Int = if (port >= 65534) port else port + 2

    private fun startUdpVideo(token: ByteArray) {
        if (udpRunning) return
        udpRunning = true
        // Datagram receive/reassembly is the latency-critical wireless path.
        // A shared Dispatchers.IO worker can be descheduled during a burst,
        // overflow the socket buffer, and turn one scheduling pause into a
        // missing inter-frame reference plus a visible keyframe recovery gap.
        udpScope.launch {
            var socket: java.net.DatagramSocket? = null
            try {
                val activeSocket = java.net.DatagramSocket()
                socket = activeSocket
                activeSocket.bindDatagramToWifiIfAvailable()
                activeSocket.soTimeout = 2000
                runCatching {
                    activeSocket.receiveBufferSize = UDP_RECEIVE_BUFFER_SIZE
                    diagLog("UDP receive buffer: ${activeSocket.receiveBufferSize} bytes")
                }.onFailure {
                    diagLog("Unable to enlarge UDP receive buffer: ${it.message}")
                }
                udpSocket = activeSocket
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
            } catch (e: Exception) {
                diagLog("UDP video unavailable (${e.javaClass.simpleName}: ${e.message}) — staying on TCP")
            } finally {
                udpRunning = false
                try {
                    socket?.close()
                } catch (_: Exception) {
                }
                udpSocket = null
            }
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

    private fun udpReceiveLoop(
        socket: java.net.DatagramSocket,
        helloPacket: java.net.DatagramPacket,
    ) {
        val datagram = ByteArray(1500)
        val packet = java.net.DatagramPacket(datagram, datagram.size)
        var lastHelloNs = System.nanoTime()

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
                    socket.receive(packet)
                } catch (_: java.net.SocketTimeoutException) {
                    continue
                } catch (_: Exception) {
                    break
                }

                reassembler.acceptPacket(datagram, packet.length, System.nanoTime())
            }
        } finally {
            reassembler.close()
        }
        diagLog("UDP video loop ended")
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
        touchScope.launch {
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
        val sentTime = ByteBuffer.wrap(timestampBytes).order(ByteOrder.LITTLE_ENDIAN).long
        val rttMs = (System.nanoTime() - sentTime) / 1_000_000.0
        onLatencyMeasured?.invoke(rttMs)
    }

    private fun updateStats(bytes: Int) {
        activeRateWindow.record(bytes, System.nanoTime())?.let { sample ->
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
        isConnected = false
        cleanup()
        onConnectionStatus?.invoke(false)
        Log.d(TAG, "Disconnected")
    }

    private fun cleanup() {
        activeRateWindow.reset()
        try {
            udpRunning = false
            try {
                udpSocket?.close()
            } catch (_: Exception) {
            }
            udpSocket = null
            isControlConnected = false
            controlOutputStream?.close()
            controlInputStream?.close()
            controlSocket?.close()
            outputStream?.close()
            inputStream?.close()
            socket?.close()

            shutdownExecutor(udpExecutor)
            shutdownExecutor(touchExecutor)
        } catch (e: Exception) {
            Log.e(TAG, "Error during cleanup", e)
        }
        controlOutputStream = null
        controlInputStream = null
        controlSocket = null
        outputStream = null
        inputStream = null
        socket = null
    }

    private fun shutdownExecutor(executor: ExecutorService) {
        executor.shutdown()
        try {
            if (!executor.awaitTermination(500, TimeUnit.MILLISECONDS)) {
                executor.shutdownNow()
                executor.awaitTermination(200, TimeUnit.MILLISECONDS)
            }
        } catch (_: InterruptedException) {
            executor.shutdownNow()
            Thread.currentThread().interrupt()
        }
    }

    private fun diagLog(msg: String) = DiagLog.log("SC", msg)

    companion object {
        private const val TAG = "StreamClient"
        private const val CONTROL_CONNECT_TIMEOUT_MS = 800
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
        private val UDP_HELLO_MAGIC = "SSUD".toByteArray()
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

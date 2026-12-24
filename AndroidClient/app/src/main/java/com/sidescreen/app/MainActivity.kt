package com.sidescreen.app

import android.annotation.SuppressLint
import android.app.Dialog
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ActivityInfo
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.hardware.usb.UsbManager
import android.media.MediaFormat
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.Window
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.constraintlayout.widget.ConstraintLayout
import androidx.constraintlayout.widget.ConstraintSet
import androidx.lifecycle.lifecycleScope
import com.google.android.material.button.MaterialButton
import com.google.android.material.slider.Slider
import com.google.android.material.switchmaterial.SwitchMaterial
import com.sidescreen.app.databinding.ActivityMainBinding
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import java.net.InetSocketAddress
import java.net.Socket
import java.util.Locale
import java.util.concurrent.atomic.AtomicReferenceArray

private fun mainDiag(msg: String) = DiagLog.log("MA", msg)

class MainActivity : AppCompatActivity() {
    private var pairingPanelLayout: PairingPanelLayout? = null
    private lateinit var wirelessController: WirelessTabController
    private val pairedHostStorage by lazy { PairedHostStorage(this) }
    private val cameraPerm by lazy { CameraPermissionManager(this) }
    private val bleEndpointResolver by lazy { BleEndpointResolver(this) }
    private lateinit var binding: ActivityMainBinding
    private lateinit var prefs: PreferencesManager
    @Volatile private var videoDecoder: VideoDecoder? = null
    private val decoderBackoff = RetryBackoff(DECODER_RETRY_DELAYS_MS)
    private val streamWifiLock by lazy { StreamWifiLock(this) }

    // Tile mode: one SurfaceView + decoder per strip, stacked so SurfaceFlinger
    // composes them (no GL pass). Decoders are read from the UDP thread.
    private var tileContainer: FrameLayout? = null
    private var tileGeometry: TileGeometry? = null
    private var tileDecoders = AtomicReferenceArray<VideoDecoder?>(0)
    @Volatile private var tileGate: TileFrameGate? = null
    private var streamClient: StreamClient? = null
    private var currentSurfaceHolder: SurfaceHolder? = null
    private var displayWidth = 0 // 0 = no config received yet
    private var displayHeight = 0 // 0 = no config received yet
    private var hostTargetFps = 0 // 0 = old host / not announced; >0 = host's configured refresh rate
    private var displayRotation = 0 // 0, 90, 180, 270 degrees
    private var wakeLock: PowerManager.WakeLock? = null
    private var pingJob: kotlinx.coroutines.Job? = null
    private val monitorUpdateLock = Any()
    private var lastStatsUiUpdateNs = 0L
    private var lastLatencyUiUpdateNs = 0L
    private var pendingBleReconnect: PairedHostStorage.Entry? = null
    private var bleResolution: BleEndpointResolver.Cancellation? = null

    // Wireless reconnect. Main thread only.
    private var endpointRace: EndpointRace<StreamClient.WirelessConnectError>? = null
    private val reconnectPolicy = ReconnectPolicy()
    private val reconnectHandler = Handler(Looper.getMainLooper())
    private var reconnecting = false
    private var reconnectAttemptRunning = false
    private var inForeground = false
    private var lastBleLookupMs = 0L
    private var wifiCallback: ConnectivityManager.NetworkCallback? = null

    // For dragging stats overlay
    private var isDraggingOverlay = false
    private var overlayDx = 0f
    private var overlayDy = 0f

    // Input prediction for low-latency gaming
    private val inputPredictor = InputPredictor()

    // Checklist status handler
    private val checklistHandler = Handler(Looper.getMainLooper())
    private var checklistRunnable: Runnable? = null
    private var expectedDisconnect = false // main thread: set by disconnect()
    private var connectionLostDialog: android.app.AlertDialog? = null
    private var isConnected = false // Track connection state to prevent checklist conflicts

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        DiagLog.init(applicationContext)
        prefs = PreferencesManager(this)

        // Allow rotation based on device sensor when not connected
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR

        // Keep screen on
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        // Enable edge-to-edge display (draw behind system bars and cutout)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }

        binding = ActivityMainBinding.inflate(layoutInflater)
        setContentView(binding.root)

        // Apply fullscreen mode immediately
        enableFullscreenMode()
        preferHighestDisplayRefreshRate()

        // Enable performance mode for gaming (after binding is initialized)
        enablePerformanceMode()

        setupSurface()
        setupUI()
        setupDraggableOverlay()
        setupSettingsButton()
        restoreOverlayPosition()
        restoreSettingsButtonPosition()
        startChecklistUpdates()
        setupModeToggle()
        setupWirelessController()
    }

    private fun setupModeToggle() {
        // Restore previous mode and reflect in toggle.
        val saved = prefs.connectionMode
        binding.modeToggleGroup.check(if (saved == ConnectionMode.WIRELESS) R.id.modeWireless else R.id.modeUSB)
        applyModeVisibility(saved)

        binding.modeToggleGroup.addOnButtonCheckedListener { _, checkedId, isChecked ->
            if (!isChecked) return@addOnButtonCheckedListener
            val mode = if (checkedId == R.id.modeWireless) ConnectionMode.WIRELESS else ConnectionMode.USB
            prefs.connectionMode = mode
            applyModeVisibility(mode)
            if (mode == ConnectionMode.WIRELESS) {
                wirelessController.show()
            }
        }
    }

    private fun applyModeVisibility(mode: ConnectionMode) {
        pairingPanelLayout?.setWireless(mode == ConnectionMode.WIRELESS)
        binding.usbModeContent.visibility = if (mode == ConnectionMode.USB) View.VISIBLE else View.GONE
        binding.wirelessModeContent.visibility = if (mode == ConnectionMode.WIRELESS) View.VISIBLE else View.GONE
        // USB checklist polls 127.0.0.1:port every 2s via adb-reverse to verify Mac
        // server reachability. While in Wireless mode that probe creates loopback
        // connections that fight the wireless session for the Mac's single client
        // slot — kicking the wireless client off seconds after it auths. Pause
        // checklist updates whenever Wireless is the active tab.
        if (mode == ConnectionMode.WIRELESS) {
            stopChecklistUpdates()
        } else {
            startChecklistUpdates()
            if (::wirelessController.isInitialized) wirelessController.hide()
        }
    }

    private fun setupWirelessController() {
        wirelessController =
            WirelessTabController(
                activity = this,
                views =
                    WirelessTabController.Views(
                        connecting = binding.wirelessConnecting,
                        firstTime = binding.wirelessFirstTime,
                        connected = binding.wirelessConnected,
                        pairedIdle = binding.wirelessPairedIdle,
                        repair = binding.wirelessTokenMismatch,
                        permDenied = binding.wirelessPermDenied,
                        manualConnection = binding.wirelessManualConnection,
                        scanButton = binding.wirelessScanButton,
                        rescanButton = binding.wirelessRescanButton,
                        disconnectButton = binding.wirelessDisconnectButton,
                        forgetButton = binding.wirelessForgetButton,
                        reconnectButton = binding.wirelessReconnectButton,
                        idleForgetButton = binding.wirelessIdleForgetButton,
                        openSettingsButton = binding.wirelessOpenSettingsButton,
                        manualConnectButton = binding.wirelessManualConnectButton,
                        manualHostLayout = binding.wirelessManualHostLayout,
                        manualPortLayout = binding.wirelessManualPortLayout,
                        manualHostInput = binding.wirelessManualHostInput,
                        manualPortInput = binding.wirelessManualPortInput,
                        manualConnectionHint = binding.wirelessManualConnectionHint,
                        connectedMacName = binding.connectedMacName,
                        connectedMacIp = binding.connectedMacIp,
                        connectingLabel = binding.connectingLabel,
                        connectingSubtitle = binding.connectingSubtitle,
                        idleMacName = binding.idleMacName,
                        idleMacIp = binding.idleMacIp,
                        repairTitle = binding.repairTitle,
                        repairMessage = binding.repairMessage,
                        discoveryPanel = binding.wirelessDiscoveryPanel,
                        discoveryStatus = binding.wirelessDiscoveryStatus,
                        discoveryResults = binding.wirelessDiscoveryResults,
                        discoveryRefresh = binding.wirelessDiscoveryRefresh,
                    ),
                storage = pairedHostStorage,
                cameraPerm = cameraPerm,
                onConnectRequested = { host, port, token, deviceName, macName ->
                    connectWireless(host, port, token, deviceName, macName)
                },
                onReconnectRequested = { entry -> resolveAndReconnect(entry) },
            )
        wirelessController.bind()
        pairingPanelLayout = PairingPanelLayout(binding.settingsPanel, binding.wirelessModeContent,
            binding.wirelessDiscoveryPanel, prefs.connectionMode == ConnectionMode.WIRELESS)
        binding.wirelessDisconnectButton.setOnClickListener { disconnect() }
        if (prefs.connectionMode == ConnectionMode.WIRELESS) {
            wirelessController.show()
        }
    }

    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: android.content.Intent?,
    ) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == WirelessTabController.REQ_SCAN) {
            if (resultCode == RESULT_OK) {
                val url = data?.getStringExtra(QRScannerActivity.EXTRA_URL) ?: return
                wirelessController.onScanResult(url)
            } else {
                wirelessController.onScanCancelled()
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == WirelessTabController.REQ_CAMERA) {
            val granted = grantResults.firstOrNull() == android.content.pm.PackageManager.PERMISSION_GRANTED
            wirelessController.onCameraPermissionResult(granted)
        } else if (requestCode == BlePermissions.REQUEST_CODE) {
            val entry = pendingBleReconnect
            pendingBleReconnect = null
            if (entry != null) {
                if (BlePermissions.isGranted(this)) {
                    discoverEndpointAndConnect(entry)
                } else {
                    mainDiag("BLE permission denied — using saved endpoint")
                    wirelessController.connectResolvedEntry(entry, discoveredOverBle = false)
                }
            }
        }
    }

    private fun resolveAndReconnect(entry: PairedHostStorage.Entry) {
        bleResolution?.cancel()
        bleResolution = null

        if (!packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_BLUETOOTH_LE)) {
            mainDiag("BLE unsupported — using saved endpoint")
            wirelessController.connectResolvedEntry(entry, discoveredOverBle = false)
            return
        }
        if (!BlePermissions.isGranted(this)) {
            pendingBleReconnect = entry
            BlePermissions.request(this)
            return
        }
        discoverEndpointAndConnect(entry)
    }

    /** Tries the saved address right away while BLE looks up the current one. */
    private fun discoverEndpointAndConnect(entry: PairedHostStorage.Entry) {
        val race = EndpointRace<StreamClient.WirelessConnectError>(entry.host)
        endpointRace = race
        lastBleLookupMs = SystemClock.elapsedRealtime()
        bleResolution?.cancel()
        bleResolution =
            bleEndpointResolver.resolve(entry.token) { endpoint ->
                bleResolution = null
                if (isFinishing || isDestroyed || endpointRace !== race) return@resolve
                if (endpoint == null) mainDiag("No authenticated BLE endpoint found for ${entry.host}:${entry.port}")
                applyRaceStep(entry, race.lookupFinished(endpoint?.host))
            }
        wirelessController.connectResolvedEntry(entry, discoveredOverBle = false)
    }

    private fun applyRaceStep(
        entry: PairedHostStorage.Entry,
        step: EndpointRace.Step<StreamClient.WirelessConnectError>,
    ) {
        when (step) {
            is EndpointRace.Step.Wait -> Unit
            is EndpointRace.Step.Fail -> {
                endpointRace = null
                finishFailedAttempt(step.error)
            }
            is EndpointRace.Step.Connect -> {
                endpointRace = null
                mainDiag("BLE reports the Mac at ${step.host}, not ${entry.host}")
                dropPendingClient()
                // BLE advertises the Mac's base port. A paired extra display
                // has its own port; keep that slot while refreshing the IP.
                wirelessController.connectResolvedEntry(entry.copy(host = step.host), discoveredOverBle = true)
            }
        }
    }

    /** Closes an attempt that has not connected yet; its callbacks are then ignored. */
    private fun dropPendingClient() {
        val pending = streamClient
        streamClient = null
        pending?.disconnect()
    }

    private fun finishFailedAttempt(error: StreamClient.WirelessConnectError) {
        if (reconnecting && error !is StreamClient.WirelessConnectError.TokenRejected) {
            scheduleReconnect()
            return
        }
        endReconnect()
        reconnectPolicy.reset()
        wirelessController.onConnectError(error)
    }

    // ==================== Automatic reconnect (wireless) ====================

    private fun startReconnect(entry: PairedHostStorage.Entry) {
        reconnecting = true
        mainDiag("Stream dropped, reconnecting to ${entry.host}:${entry.port}")
        connectionLostDialog?.dismiss()
        connectionLostDialog =
            android.app.AlertDialog
                .Builder(this)
                .setTitle("Connection lost")
                .setMessage("Reconnecting to ${entry.macName}…")
                .setCancelable(false)
                .setNegativeButton("Stop") { _, _ -> cancelReconnect() }
                .show()
        watchWifi()
        scheduleReconnect()
    }

    private fun scheduleReconnect() {
        reconnectAttemptRunning = false
        reconnectHandler.removeCallbacksAndMessages(null)
        if (!reconnecting || !inForeground) return // onResume starts a fresh window
        val delayMs = reconnectPolicy.nextDelayMs(SystemClock.elapsedRealtime())
        if (delayMs == null) {
            mainDiag("Automatic reconnect gave up after ${reconnectPolicy.attemptCount} attempts")
            endReconnect()
            reconnectPolicy.reset()
            wirelessController.onStreamDisconnected()
            showConnectionLost()
            return
        }
        reconnectHandler.postDelayed(::attemptReconnect, delayMs)
    }

    private fun attemptReconnect() {
        reconnectHandler.removeCallbacksAndMessages(null)
        if (!reconnecting) return
        val entry = pairedHostStorage.load() ?: return cancelReconnect()
        reconnectAttemptRunning = true
        // The address rarely changes, and Android silently drops scans started
        // more than five times in 30 s: skip BLE at first, then space it out.
        val mayScan =
            reconnectPolicy.attemptCount > 1 &&
                SystemClock.elapsedRealtime() - lastBleLookupMs >= BLE_LOOKUP_INTERVAL_MS &&
                packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_BLUETOOTH_LE) &&
                BlePermissions.isGranted(this)
        if (mayScan) {
            discoverEndpointAndConnect(entry)
        } else {
            wirelessController.connectResolvedEntry(entry, discoveredOverBle = false)
        }
    }

    private fun cancelReconnect() {
        endReconnect()
        reconnectPolicy.reset()
        dropPendingClient()
        wirelessController.onStreamDisconnected()
    }

    /** Leaves reconnect mode, whether it worked, failed or was cancelled. */
    private fun endReconnect() {
        reconnecting = false
        reconnectAttemptRunning = false
        reconnectHandler.removeCallbacksAndMessages(null)
        endpointRace = null
        bleResolution?.cancel()
        bleResolution = null
        wifiCallback?.let { callback ->
            runCatching { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(callback) }
        }
        wifiCallback = null
        connectionLostDialog?.dismiss()
        connectionLostDialog = null
    }

    /** Wi-Fi coming back beats waiting for the next scheduled attempt. */
    private fun watchWifi() {
        if (wifiCallback != null) return
        val callback =
            object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    runOnUiThread {
                        // Only bring a waiting attempt forward, never start a second one.
                        if (reconnecting && inForeground && !reconnectAttemptRunning) attemptReconnect()
                    }
                }
            }
        val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
        runCatching {
            getSystemService(ConnectivityManager::class.java).registerNetworkCallback(request, callback)
            wifiCallback = callback
        }.onFailure { mainDiag("Wi-Fi watch unavailable: ${it.message}") }
    }

    /**
     * Enable performance mode for streaming
     * NOTE: setSustainedPerformanceMode is DISABLED - it causes thermal throttling
     * which makes the entire device laggy. Normal power management is more efficient.
     */
    private fun enablePerformanceMode() {
        try {
            // REMOVED: setSustainedPerformanceMode(true)
            // Sustained performance mode forces max CPU/GPU clocks which causes
            // thermal throttling on extended use, making the device laggy.
            // Let the SoC manage power efficiently instead.

            // Use PARTIAL_WAKE_LOCK with timeout to prevent battery drain
            // Screen is already kept on via FLAG_KEEP_SCREEN_ON
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock =
                powerManager.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "SideScreen::PerformanceMode",
                )
            // 30 minute timeout instead of infinite acquire
            wakeLock?.acquire(30 * 60 * 1000L)

            log("🎮 Performance mode ENABLED (balanced)")
        } catch (e: Exception) {
            log("⚠️ Performance mode failed: ${e.message}")
        }
    }

    private fun preferHighestDisplayRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return

        try {
            val displayObj =
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display
                } else {
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay
                } ?: return

            // When the host announced its configured fps, target the panel
            // mode closest to it (preferring >= target so we never undershoot
            // the stream rate). Matching the stream cadence avoids the judder
            // and extra buffering of rendering a 60fps stream on a 144Hz mode
            // or vice versa. Old hosts (hostTargetFps == 0): keep max mode.
            val target = hostTargetFps
            val bestMode =
                if (target > 0) {
                    displayObj.supportedModes.minWithOrNull(
                        compareBy(
                            { if (it.refreshRate >= target - 0.5f) 0 else 1 }, // prefer modes >= target
                            { kotlin.math.abs(it.refreshRate - target) }, // then closest
                            { -(it.physicalWidth * it.physicalHeight) }, // then highest res
                        ),
                    )
                } else {
                    displayObj.supportedModes.maxWithOrNull(
                        compareBy(
                            { it.refreshRate },
                            { it.physicalWidth * it.physicalHeight },
                        ),
                    )
                } ?: return

            val attrs = window.attributes
            attrs.preferredDisplayModeId = bestMode.modeId
            attrs.preferredRefreshRate = bestMode.refreshRate
            window.attributes = attrs

            mainDiag(
                "Preferred display mode: ${bestMode.physicalWidth}x${bestMode.physicalHeight} " +
                    "@ ${bestMode.refreshRate}Hz (hostTarget=${if (target > 0) "$target" else "none"})",
            )
        } catch (e: Exception) {
            mainDiag("Failed to set preferred refresh rate: ${e.message}")
        }
    }

    /**
     * Enable fullscreen immersive mode
     * Uses modern WindowInsets API on Android R+ for better system compatibility
     * Also handles display cutout (notch) to use full screen area
     */
    private fun enableFullscreenMode() {
        // Ensure we draw behind the cutout
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
            )
        }
    }

    /**
     * Disable fullscreen mode (when disconnected)
     */
    private fun disableFullscreenMode() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.show(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_VISIBLE
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun setupSurface() {
        binding.surfaceView.holder.addCallback(
            object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) {
                    mainDiag("surfaceCreated")
                    log("Surface created")
                }

                override fun surfaceChanged(
                    holder: SurfaceHolder,
                    format: Int,
                    width: Int,
                    height: Int,
                ) {
                    mainDiag("surfaceChanged: ${width}x$height")
                    log("Surface changed: ${width}x$height")
                    // Don't initialize decoder here — wait for display config
                    // from the server so we use the correct resolution.
                    // Store the holder so we can initialize later.
                    currentSurfaceHolder = holder
                    // If we already have a display config (reconnect case), init now
                    if (displayWidth > 0 && displayHeight > 0 && videoDecoder == null) {
                        initializeDecoder(holder)
                    }
                }

                override fun surfaceDestroyed(holder: SurfaceHolder) {
                    mainDiag("surfaceDestroyed")
                    log("Surface destroyed")
                    // Only release decoder, NOT the connection.
                    videoDecoder?.release()
                    videoDecoder = null
                }
            },
        )

        binding.surfaceView.setOnTouchListener { view, event ->
            handleTouch(view, event)
            true
        }
    }

    /**
     * Keep the decoder output buffer identical to the negotiated stream and
     * preserve aspect ratio when SurfaceFlinger maps it onto the tablet panel.
     * This leaves exactly one intentional presentation scale after decoding.
     */
    private fun configureRenderSurface(
        width: Int,
        height: Int,
        onConfigured: () -> Unit,
    ) {
        runOnUiThread {
            currentSurfaceHolder?.setFixedSize(width, height)
            val params = binding.surfaceView.layoutParams as ConstraintLayout.LayoutParams
            params.dimensionRatio = "$width:$height"
            binding.surfaceView.layoutParams = params
            binding.surfaceView.requestLayout()
            mainDiag("Render surface configured: buffer=${width}x$height, ratio=${width}:$height")
            onConfigured()
        }
    }

    private fun setupUI() {
        binding.connectButton.setOnClickListener {
            var host =
                binding.hostInput.text
                    .toString()
                    .ifEmpty { "127.0.0.1" }
            val port =
                binding.portInput.text
                    .toString()
                    .toIntOrNull() ?: 54321

            // Convert localhost to 127.0.0.1 for better Android compatibility
            if (host.equals("localhost", ignoreCase = true)) {
                host = "127.0.0.1"
            }

            // Validate input
            if (host.isBlank()) {
                showError("Please enter a host address")
                return@setOnClickListener
            }

            updateStatus("Connecting...")
            connect(host, port)
        }

        binding.disconnectButton.setOnClickListener {
            disconnect()
        }

        // Advanced settings toggle
        var advancedVisible = false
        binding.showAdvanced.setOnClickListener {
            advancedVisible = !advancedVisible
            binding.advancedSettings.visibility = if (advancedVisible) View.VISIBLE else View.GONE
            binding.showAdvanced.text = if (advancedVisible) "Hide Advanced Settings" else "Advanced Settings"
        }

        // Initial status
        updateStatus("Ready to connect")
    }

    /**
     * Main thread, before [isConnected] changes. A stream that ends without
     * [disconnect] (cable pulled, adb gone, Mac stopped) gets a dialog: the
     * last frame otherwise stays on screen and looks like a frozen stream.
     */
    private fun noteConnectionStatus(connected: Boolean) {
        if (connected) {
            expectedDisconnect = false
            connectionLostDialog?.dismiss()
            connectionLostDialog = null
            return
        }
        if (!isConnected || expectedDisconnect || isFinishing || isDestroyed) return
        showConnectionLost()
    }

    private fun showConnectionLost() {
        connectionLostDialog?.dismiss()
        val usb = prefs.connectionMode == ConnectionMode.USB
        connectionLostDialog =
            android.app.AlertDialog
                .Builder(this)
                .setTitle("Connection lost")
                .setMessage(
                    if (usb) {
                        "The stream from the Mac stopped. Check the USB cable and that USB debugging is still allowed, then connect again."
                    } else {
                        "The stream from the Mac stopped. Check that both devices are on the same Wi-Fi and that the Mac is still streaming, then connect again."
                    },
                ).setPositiveButton("OK", null)
                .setOnDismissListener { connectionLostDialog = null }
                .show()
    }

    private fun showError(message: String) {
        runOnUiThread {
            android.app.AlertDialog
                .Builder(this)
                .setTitle("Connection Error")
                .setMessage(message)
                .setPositiveButton("OK", null)
                .show()
        }
    }

    private fun updateStatus(status: String) {
        runOnUiThread {
            binding.statusText.text = status
        }
    }

    @SuppressLint("ClickableViewAccessibility", "InflateParams")
    private fun setupDraggableOverlay() {
        binding.statusBar.setOnTouchListener { view, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    isDraggingOverlay = true
                    overlayDx = view.x - event.rawX
                    overlayDy = view.y - event.rawY
                    true
                }

                MotionEvent.ACTION_MOVE -> {
                    if (isDraggingOverlay) {
                        // Calculate new position
                        var newX = event.rawX + overlayDx
                        var newY = event.rawY + overlayDy

                        // Get screen bounds
                        val parent = view.parent as View
                        val maxX = parent.width - view.width.toFloat()
                        val maxY = parent.height - view.height.toFloat()

                        // Constrain to screen bounds
                        newX = newX.coerceIn(0f, maxX)
                        newY = newY.coerceIn(0f, maxY)

                        view
                            .animate()
                            .x(newX)
                            .y(newY)
                            .setDuration(0)
                            .start()
                    }
                    true
                }

                MotionEvent.ACTION_UP -> {
                    if (isDraggingOverlay) {
                        // Save position
                        prefs.overlayX = view.x
                        prefs.overlayY = view.y
                        isDraggingOverlay = false
                    }
                    true
                }

                else -> {
                    false
                }
            }
        }
    }

    private fun restoreOverlayPosition() {
        val x = prefs.overlayX
        val y = prefs.overlayY

        if (x >= 0 && y >= 0) {
            binding.statusBar.post {
                binding.statusBar.x = x
                binding.statusBar.y = y
            }
        }

        // Apply opacity to both overlay and settings button
        val opacity = prefs.overlayOpacity
        updateOverlayOpacity(opacity)
        updateSettingsButtonOpacity(opacity)

        // Apply visibility
        updateOverlayVisibility(prefs.showStatsOverlay)
    }

    private fun updateOverlayOpacity(opacity: Float) {
        binding.statusBar.alpha = opacity
    }

    private fun updateOverlayVisibility(show: Boolean) {
        if (streamClient != null && show) {
            binding.statusBar.visibility = View.VISIBLE
            // Restore position when showing
            val x = prefs.overlayX
            val y = prefs.overlayY
            if (x >= 0 && y >= 0) {
                binding.statusBar.post {
                    binding.statusBar.x = x
                    binding.statusBar.y = y
                }
            }
        } else {
            binding.statusBar.visibility = View.GONE
        }
    }

    @SuppressLint("InflateParams", "SetTextI18n")
    private fun showSettingsDialog() {
        val dialog = Dialog(this)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        dialog.setContentView(R.layout.dialog_settings)
        dialog.window?.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))

        val view = dialog.findViewById<View>(android.R.id.content)
        val showStatsSwitch = view.findViewById<SwitchMaterial>(R.id.showStatsSwitch)
        val opacitySlider = view.findViewById<Slider>(R.id.opacitySlider)
        val opacityValue = view.findViewById<TextView>(R.id.opacityValue)
        val resetButton = view.findViewById<View>(R.id.resetPositionButton)
        val resetSettingsBtn = view.findViewById<View>(R.id.resetSettingsButton)
        val disconnectButton = view.findViewById<View>(R.id.disconnectSettingsButton)
        val closeButton = view.findViewById<View>(R.id.closeButton)

        // Only show Disconnect when actually streaming. Otherwise the button is
        // a no-op and confuses users into clicking it twice.
        disconnectButton.visibility = if (isConnected) View.VISIBLE else View.GONE

        // Position buttons (8 directions)
        val cornerTopLeft = view.findViewById<MaterialButton>(R.id.cornerTopLeft)
        val cornerTopRight = view.findViewById<MaterialButton>(R.id.cornerTopRight)
        val cornerBottomLeft = view.findViewById<MaterialButton>(R.id.cornerBottomLeft)
        val cornerBottomRight = view.findViewById<MaterialButton>(R.id.cornerBottomRight)
        val positionTopCenter = view.findViewById<MaterialButton>(R.id.positionTopCenter)
        val positionBottomCenter = view.findViewById<MaterialButton>(R.id.positionBottomCenter)
        val positionCenterLeft = view.findViewById<MaterialButton>(R.id.positionCenterLeft)
        val positionCenterRight = view.findViewById<MaterialButton>(R.id.positionCenterRight)

        // Load current settings
        showStatsSwitch.isChecked = prefs.showStatsOverlay
        opacitySlider.value = prefs.overlayOpacity
        opacityValue.text = "${(prefs.overlayOpacity * 100).toInt()}%"

        // Highlight current position selection (8 positions)
        // 0=BottomRight, 1=BottomLeft, 2=TopRight, 3=TopLeft
        // 4=TopCenter, 5=BottomCenter, 6=CenterLeft, 7=CenterRight
        fun updatePositionSelection(selectedPosition: Int) {
            val buttons =
                listOf(
                    cornerBottomRight,
                    cornerBottomLeft,
                    cornerTopRight,
                    cornerTopLeft,
                    positionTopCenter,
                    positionBottomCenter,
                    positionCenterLeft,
                    positionCenterRight,
                )
            buttons.forEachIndexed { index, button ->
                if (index == selectedPosition) {
                    button.backgroundTintList =
                        android.content.res.ColorStateList
                            .valueOf(0x334CAF50)
                } else {
                    button.backgroundTintList = null
                }
            }
        }
        updatePositionSelection(prefs.settingsButtonCorner)

        // Setup listeners
        showStatsSwitch.setOnCheckedChangeListener { _, isChecked ->
            prefs.showStatsOverlay = isChecked
            updateOverlayVisibility(isChecked)
        }

        opacitySlider.addOnChangeListener { _, value, _ ->
            prefs.overlayOpacity = value
            updateOverlayOpacity(value)
            updateSettingsButtonOpacity(value)
            opacityValue.text = "${(value * 100).toInt()}%"
        }

        resetButton.setOnClickListener {
            prefs.overlayX = -1f
            prefs.overlayY = -1f
            // Use displayMetrics for reliable positioning
            val dm = resources.displayMetrics
            binding.statusBar
                .animate()
                .x(dm.widthPixels - binding.statusBar.width - 48f)
                .y(48f)
                .setDuration(300)
                .start()
        }

        // Position button listeners (8 directions)
        cornerBottomRight.setOnClickListener {
            prefs.settingsButtonCorner = 0
            updatePositionSelection(0)
            updateSettingsButtonPosition(0)
        }

        cornerBottomLeft.setOnClickListener {
            prefs.settingsButtonCorner = 1
            updatePositionSelection(1)
            updateSettingsButtonPosition(1)
        }

        cornerTopRight.setOnClickListener {
            prefs.settingsButtonCorner = 2
            updatePositionSelection(2)
            updateSettingsButtonPosition(2)
        }

        cornerTopLeft.setOnClickListener {
            prefs.settingsButtonCorner = 3
            updatePositionSelection(3)
            updateSettingsButtonPosition(3)
        }

        positionTopCenter.setOnClickListener {
            prefs.settingsButtonCorner = 4
            updatePositionSelection(4)
            updateSettingsButtonPosition(4)
        }

        positionBottomCenter.setOnClickListener {
            prefs.settingsButtonCorner = 5
            updatePositionSelection(5)
            updateSettingsButtonPosition(5)
        }

        positionCenterLeft.setOnClickListener {
            prefs.settingsButtonCorner = 6
            updatePositionSelection(6)
            updateSettingsButtonPosition(6)
        }

        positionCenterRight.setOnClickListener {
            prefs.settingsButtonCorner = 7
            updatePositionSelection(7)
            updateSettingsButtonPosition(7)
        }

        resetSettingsBtn.setOnClickListener {
            prefs.settingsButtonCorner = 0
            updatePositionSelection(0)
            updateSettingsButtonPosition(0)
        }

        disconnectButton.setOnClickListener {
            dialog.dismiss()
            disconnect()
        }

        closeButton.setOnClickListener {
            dialog.dismiss()
        }

        dialog.show()

        // Cap dialog height to 85% of screen so content scrolls on smaller screens / landscape
        dialog.window?.let { win ->
            val maxH = (resources.displayMetrics.heightPixels * 0.85).toInt()
            win.setLayout(WindowManager.LayoutParams.MATCH_PARENT, maxH)
        }
    }

    private fun updateSettingsButtonOpacity(opacity: Float) {
        binding.settingsButton.alpha = opacity
    }

    private fun setupSettingsButton() {
        // Simple click to show settings dialog
        // Position can be changed via corner buttons in settings
        binding.settingsButton.setOnClickListener {
            showSettingsDialog()
        }
    }

    private fun restoreSettingsButtonPosition() {
        updateSettingsButtonPosition(prefs.settingsButtonCorner)
    }

    /**
     * Use ConstraintSet to position settings button - most reliable method
     * Works correctly with orientation changes
     * Supports 8 positions: 4 corners + 4 edges
     */
    private fun updateSettingsButtonPosition(position: Int) {
        val constraintLayout = binding.root as ConstraintLayout
        val constraintSet = ConstraintSet()
        constraintSet.clone(constraintLayout)

        val buttonId = binding.settingsButton.id
        val marginDp = (24 * resources.displayMetrics.density).toInt()

        // Clear all constraints first
        constraintSet.clear(buttonId, ConstraintSet.TOP)
        constraintSet.clear(buttonId, ConstraintSet.BOTTOM)
        constraintSet.clear(buttonId, ConstraintSet.START)
        constraintSet.clear(buttonId, ConstraintSet.END)

        when (position) {
            0 -> { // Bottom Right (default)
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }

            1 -> { // Bottom Left
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.START,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.START,
                    marginDp,
                )
            }

            2 -> { // Top Right
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, marginDp)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }

            3 -> { // Top Left
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, marginDp)
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.START,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.START,
                    marginDp,
                )
            }

            4 -> { // Top Center
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, marginDp)
                constraintSet.connect(buttonId, ConstraintSet.START, ConstraintSet.PARENT_ID, ConstraintSet.START, 0)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, 0)
            }

            5 -> { // Bottom Center
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(buttonId, ConstraintSet.START, ConstraintSet.PARENT_ID, ConstraintSet.START, 0)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, 0)
            }

            6 -> { // Center Left
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, 0)
                constraintSet.connect(buttonId, ConstraintSet.BOTTOM, ConstraintSet.PARENT_ID, ConstraintSet.BOTTOM, 0)
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.START,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.START,
                    marginDp,
                )
            }

            7 -> { // Center Right
                constraintSet.connect(buttonId, ConstraintSet.TOP, ConstraintSet.PARENT_ID, ConstraintSet.TOP, 0)
                constraintSet.connect(buttonId, ConstraintSet.BOTTOM, ConstraintSet.PARENT_ID, ConstraintSet.BOTTOM, 0)
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }

            else -> { // Default to bottom right
                constraintSet.connect(
                    buttonId,
                    ConstraintSet.BOTTOM,
                    ConstraintSet.PARENT_ID,
                    ConstraintSet.BOTTOM,
                    marginDp,
                )
                constraintSet.connect(buttonId, ConstraintSet.END, ConstraintSet.PARENT_ID, ConstraintSet.END, marginDp)
            }
        }

        // Reset any absolute positioning that might have been set
        binding.settingsButton.translationX = 0f
        binding.settingsButton.translationY = 0f

        constraintSet.applyTo(constraintLayout)
    }

    /**
     * Display config from a new Mac always arrives AFTER codecSelected, so a
     * missing negotiation at this point proves the Mac app predates H.264
     * support — surface that instead of a silent black screen.
     */
    private fun warnIfAvcOnlyWithoutNegotiation() {
        if (!CodecCapabilities.hasHevcDecoder && streamClient?.codecNegotiated != true) {
            mainDiag("AVC-only device but Mac did not negotiate codec — Mac app too old")
            runOnUiThread {
                updateStatus("This device has no HEVC decoder. Update the SideScreen Mac app to enable H.264 support.")
            }
        }
    }

    private fun initializeDecoder(holder: SurfaceHolder) {
        mainDiag(
            "initializeDecoder called, surface=${holder.surface}, " +
                "valid=${holder.surface.isValid}, res=${displayWidth}x$displayHeight",
        )
        if (displayWidth <= 0 || displayHeight <= 0) {
            mainDiag("initializeDecoder skipped — no display config yet")
            return
        }
        try {
            // Pass display for vsync-aligned frame presentation
            // Use modern API on Android R+, fallback to deprecated for older versions
            val displayObj =
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display // Activity.getDisplay() - modern API
                } else {
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay
                }
            val mime =
                if (streamClient?.streamCodecIsHevc == false) {
                    MediaFormat.MIMETYPE_VIDEO_AVC
                } else {
                    MediaFormat.MIMETYPE_VIDEO_HEVC
                }
            videoDecoder =
                VideoDecoder(
                    holder.surface,
                    displayObj,
                    displayWidth,
                    displayHeight,
                    mime,
                    targetFps = hostTargetFps,
                    bitDepth = streamClient?.streamBitDepth ?: 8,
                    onTenBitFailure = { reason -> streamClient?.requestEightBitFallback(reason) },
                    onLost = { lost ->
                        runOnUiThread {
                            if (videoDecoder === lost) {
                                videoDecoder = null
                                lost.release()
                                retryDecoder(holder)
                            }
                        }
                    },
                )
            decoderBackoff.started(SystemClock.elapsedRealtime())
            // Wire up buffer release callback
            videoDecoder?.onFrameDecoded = { buffer ->
                streamClient?.releaseBuffer(buffer)
            }
            videoDecoder?.onStages = { stages -> streamClient?.reportStages(stages) }
            videoDecoder?.onKeyframeRequired = { force, reason ->
                streamClient?.requestKeyframe(force = force, reason = reason)
            }
            videoDecoder?.onReceiverStats = { fps, age, pending ->
                streamClient?.reportDecoderStats(fps, age, pending)
            }
            videoDecoder?.onFrameStats = { fps, jitterMs ->
                streamClient?.reportPresentationStats(fps, jitterMs)
                mainDiag("Rendered FPS: ${"%.1f".format(fps)}, jitter=${"%.1f".format(jitterMs)}ms")
            }
            streamClient?.requestKeyframe(force = true, reason = "decoder initialized")
            mainDiag("Decoder initialized OK ${displayWidth}x$displayHeight mime=$mime, videoDecoder=$videoDecoder")
            log("✅ Decoder initialized ${displayWidth}x$displayHeight $mime (${displayObj?.refreshRate ?: 60f}Hz)")
        } catch (e: Exception) {
            streamClient?.requestEightBitFallback("Decoder initialization: ${e.message}")
            mainDiag("Decoder init FAILED: ${e.message}")
            log("❌ Failed to initialize decoder: ${e.message}")
            runOnUiThread {
                updateStatus("Video decoder failed: ${e.message}")
            }
            retryDecoder(holder)
        }
    }

    /** Main thread. Without a surface there is nothing to do: its return creates the decoder. */
    private fun retryDecoder(holder: SurfaceHolder) {
        val delayMs = decoderBackoff.failed(SystemClock.elapsedRealtime())
        mainDiag("Decoder lost or failed — trying again in ${delayMs}ms")
        binding.root.postDelayed({
            if (videoDecoder == null && tileGeometry == null && currentSurfaceHolder === holder && holder.surface.isValid) {
                initializeDecoder(holder)
            }
        }, delayMs)
    }

    /** Main thread. A null geometry returns to the single full-frame surface. */
    @SuppressLint("ClickableViewAccessibility")
    private fun applyTileLayout(geometry: TileGeometry?) {
        teardownTiles()
        if (geometry == null) {
            binding.surfaceView.visibility = View.VISIBLE // recreates the full-frame decoder
            return
        }
        tileGeometry = geometry
        val decoders = AtomicReferenceArray<VideoDecoder?>(geometry.strips.size)
        tileDecoders = decoders
        val mainHandler = android.os.Handler(mainLooper)
        tileGate =
            TileFrameGate(
                schedule = { delayMs, block -> mainHandler.postDelayed(block, delayMs) },
                timeoutMs = { streamClient?.tileGateWaitMs() ?: 33L },
                pacer = FramePacer(::framePacing),
            )
        val root = binding.root as ConstraintLayout
        val container = FrameLayout(this).apply { id = View.generateViewId() }
        val backoffs = List(geometry.strips.size) { RetryBackoff(DECODER_RETRY_DELAYS_MS) }
        val params = ConstraintLayout.LayoutParams(0, 0).apply {
            topToTop = ConstraintLayout.LayoutParams.PARENT_ID
            bottomToBottom = ConstraintLayout.LayoutParams.PARENT_ID
            startToStart = ConstraintLayout.LayoutParams.PARENT_ID
            endToEnd = ConstraintLayout.LayoutParams.PARENT_ID
            dimensionRatio = "${geometry.width}:${geometry.height}"
        }
        // Directly above the main surface, below the floating controls.
        root.addView(container, root.indexOfChild(binding.surfaceView) + 1, params)
        geometry.strips.forEachIndexed { index, strip ->
            val view = SurfaceView(this)
            view.holder.setFixedSize(geometry.width, strip.height)
            view.holder.addCallback(
                object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) {}

                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                        if (tileDecoders === decoders && decoders.get(index) == null) {
                            createTileDecoder(index, strip.height, holder, decoders, backoffs[index])
                        }
                    }

                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                        decoders.getAndSet(index, null)?.release()
                    }
                },
            )
            container.addView(view, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, 1))
        }
        // Whole-pixel strip bounds from the container height: neighbours share
        // an edge exactly, so no seam or gap at any panel scale.
        container.addOnLayoutChangeListener { v, _, top, _, bottom, _, oldTop, _, oldBottom ->
            if (bottom - top == oldBottom - oldTop) return@addOnLayoutChangeListener
            val bounds = geometry.viewBounds(bottom - top)
            v.post {
                for (i in bounds.indices) {
                    val child = (v as FrameLayout).getChildAt(i) ?: continue
                    val lp = child.layoutParams as FrameLayout.LayoutParams
                    lp.topMargin = bounds[i].first
                    lp.height = bounds[i].last - bounds[i].first + 1
                    child.layoutParams = lp
                }
            }
        }
        container.setOnTouchListener { view, event ->
            handleTouch(view, event)
            true
        }
        tileContainer = container
        // Release the full-frame decoder; it is recreated if tiles end.
        binding.surfaceView.visibility = View.INVISIBLE
        mainDiag("Tile surfaces: ${geometry.strips.size} strips of ${geometry.width}x${geometry.height}")
    }

    /** Read again now and then: both the stream rate and the panel mode can change. */
    private fun framePacing(): FramePacer.Timing? {
        val panel =
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) display else @Suppress("DEPRECATION") windowManager.defaultDisplay)
                ?: return null
        return FramePacer.Timing.of(hostTargetFps, panel.refreshRate, panel.presentationDeadlineNanos)
    }

    private fun createTileDecoder(
        index: Int,
        stripHeight: Int,
        holder: SurfaceHolder,
        decoders: AtomicReferenceArray<VideoDecoder?>,
        backoff: RetryBackoff,
    ) {
        val geometry = tileGeometry ?: return
        // A strip without a decoder stays frozen while the rest of the stream
        // looks healthy, so nothing else would ever bring it back.
        fun retry() {
            tileGate?.stripBroke(index) // the other strips must not wait for it
            val delayMs = backoff.failed(SystemClock.elapsedRealtime())
            mainDiag("Tile decoder $index lost or failed — trying again in ${delayMs}ms")
            binding.root.postDelayed({
                if (tileDecoders === decoders && decoders.get(index) == null && holder.surface.isValid) {
                    createTileDecoder(index, stripHeight, holder, decoders, backoff)
                }
            }, delayMs)
        }
        try {
            val displayObj =
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) display else @Suppress("DEPRECATION") windowManager.defaultDisplay
            val decoder =
                VideoDecoder(
                    holder.surface, displayObj, geometry.width, stripHeight, MediaFormat.MIMETYPE_VIDEO_HEVC,
                    targetFps = hostTargetFps, bitDepth = streamClient?.streamBitDepth ?: 8,
                    dropStaleOutput = false,
                    tileGate = tileGate,
                    tileIndex = index,
                    onLost = { lost ->
                        runOnUiThread {
                            if (decoders.compareAndSet(index, lost, null)) {
                                lost.release()
                                retry()
                            }
                        }
                    },
                )
            decoder.onFrameDecoded = { buffer -> streamClient?.releaseBuffer(buffer) }
            decoder.onStages = { stages -> streamClient?.reportStages(stages) }
            decoder.onKeyframeRequired = { _, reason -> streamClient?.requestTileKeyframe(index, reason) }
            if (index == 0) {
                // One strip's decoder stats stand in for the stream (all strips share the codec setup).
                decoder.onReceiverStats = { fps, age, pending -> streamClient?.reportDecoderStats(fps, age, pending) }
                decoder.onFrameStats = { fps, jitterMs -> streamClient?.reportPresentationStats(fps, jitterMs) }
            }
            decoders.set(index, decoder)
            backoff.started(SystemClock.elapsedRealtime())
            streamClient?.requestTileKeyframe(index, "strip decoder ready")
            mainDiag("Tile decoder $index ready: ${geometry.width}x$stripHeight")
        } catch (e: Exception) {
            mainDiag("Tile decoder $index failed: ${e.message}")
            retry()
        }
    }

    private fun teardownTiles() {
        val decoders = tileDecoders
        tileDecoders = AtomicReferenceArray(0)
        tileGate?.close()
        tileGate = null
        for (i in 0 until decoders.length()) decoders.getAndSet(i, null)?.release()
        tileContainer?.let { (binding.root as ConstraintLayout).removeView(it) }
        tileContainer = null
        tileGeometry = null
    }

    /** Main thread: detach the old stream before restoring surfaces or orientation. */
    private fun resetStreamRenderer() {
        displayWidth = 0
        displayHeight = 0
        hostTargetFps = 0
        val decoder = videoDecoder
        videoDecoder = null
        decoder?.release()
        teardownTiles()
        binding.surfaceView.visibility = View.VISIBLE
        currentSurfaceHolder?.setSizeFromLayout()
        val params = binding.surfaceView.layoutParams as ConstraintLayout.LayoutParams
        params.dimensionRatio = null
        binding.surfaceView.layoutParams = params
        binding.surfaceView.requestLayout()
    }

    private fun applyDisplayConfiguration(
        width: Int,
        height: Int,
        rotation: Int,
    ) {
        mainDiag("onDisplaySize: ${width}x$height @ $rotation°")
        warnIfAvcOnlyWithoutNegotiation()
        displayWidth = width
        displayHeight = height
        displayRotation = rotation

        configureRenderSurface(width, height) {
            val selectedMime = if (streamClient?.streamCodecIsHevc == false)
                MediaFormat.MIMETYPE_VIDEO_AVC else MediaFormat.MIMETYPE_VIDEO_HEVC
            // Reconnect may keep the same dimensions while changing codec/depth.
            // Validate at the point of creation, including legacy HEVC hosts
            // which never send codecSelected.
            if (videoDecoder?.let { it.mime != selectedMime ||
                    it.bitDepth != (streamClient?.streamBitDepth ?: 8) } == true) {
                videoDecoder?.release()
                videoDecoder = null
            }
            if (videoDecoder != null) {
                videoDecoder?.updateResolution(width, height)
            } else {
                val holder = currentSurfaceHolder
                if (holder != null && holder.surface.isValid) {
                    mainDiag("Display config arrived, initializing decoder ${width}x$height")
                    if (videoDecoder == null) {
                        initializeDecoder(holder)
                    }
                } else {
                    mainDiag("Display config arrived but no valid surface yet")
                }
            }
            binding.resolutionText.text = "${width}x$height"
            applyRotation(rotation)
        }
        log("Display: ${width}x$height @ $rotation°")
    }

    /** Needed on every path: the client advertises tiles whichever way it connects. */
    private fun setupTileCallbacks() {
        streamClient?.onTileLayout = { geometry -> runOnUiThread { applyTileLayout(geometry) } }
        streamClient?.onTileFrameReceived = { tile, data, size, timestamp, isKeyframe, group ->
            val decoders = tileDecoders
            val dec = if (tile < decoders.length()) decoders.get(tile) else null
            if (dec != null) dec.decode(data, size, timestamp, isKeyframe, group) else streamClient?.releaseBuffer(data)
        }
        streamClient?.onTileBroken = { tile -> tileGate?.stripBroke(tile) }
        streamClient?.tileGroupCounts = { tileGate?.takeCounts() ?: (0 to 0) }
    }

    /**
     * Wire up the StreamClient callbacks of a wireless connection (USB connect() has its own).
     */
    private fun setupStreamClientCallbacks() {
        val client = streamClient ?: return
        streamClient?.wifiLockMode = { streamWifiLock.mode }
        setupTileCallbacks()
        streamClient?.onFrameReceived = { frameData, frameSize, timestamp, isKeyframe ->
            val dec = videoDecoder
            if (dec != null) {
                dec.decode(frameData, frameSize, timestamp, isKeyframe)
            } else {
                streamClient?.releaseBuffer(frameData)
            }
        }

        videoDecoder?.onFrameDecoded = { buffer ->
            streamClient?.releaseBuffer(buffer)
        }

        streamClient?.onLatencyMeasured = { rttMs ->
            publishLatency(rttMs)
        }

        streamClient?.onConnectionStatus = { connected ->
            runOnUiThread {
                if (streamClient !== client) return@runOnUiThread // replaced or cancelled attempt
                if (!connected) resetStreamRenderer()
                val now = SystemClock.elapsedRealtime()
                val lostEntry =
                    if (connected || !isConnected || expectedDisconnect || isFinishing || isDestroyed) {
                        null
                    } else {
                        pairedHostStorage.load()?.takeIf { reconnectPolicy.shouldReconnect(client.endReason, now) }
                    }
                if (connected) {
                    endReconnect()
                    reconnectPolicy.sessionStarted(now)
                }
                if (lostEntry == null) noteConnectionStatus(connected)
                isConnected = connected
                streamWifiLock.set(connected && prefs.connectionMode == ConnectionMode.WIRELESS)
                if (connected) {
                    updateStatus("Connected - Streaming active")
                } else {
                    updateStatus("Disconnected")
                }
                binding.connectButton.isEnabled = !connected
                binding.disconnectButton.isEnabled = connected
                binding.statusIndicator.setBackgroundResource(
                    if (connected) android.R.color.holo_green_light else android.R.color.holo_red_light,
                )
                if (connected) {
                    startPingTimer()
                    stopChecklistUpdates()
                    enableFullscreenMode()
                    preferHighestDisplayRefreshRate()
                    binding.settingsPanel.visibility = View.GONE
                    binding.settingsButton.visibility = View.VISIBLE
                    restoreSettingsButtonPosition()
                    updateOverlayVisibility(prefs.showStatsOverlay)
                    // For wireless mode, transition controller to CONNECTED here —
                    // not in MainActivity.connectWireless's coroutine after the
                    // receive loop returns (that runs AFTER disconnect, causing
                    // a stale CONNECTED transition that hides the PAIRED_IDLE UI).
                    if (prefs.connectionMode == ConnectionMode.WIRELESS) {
                        val entry = pairedHostStorage.load()
                        wirelessController.onConnectSuccess(
                            entry?.macName ?: "Mac",
                            entry?.host ?: "—",
                        )
                    }
                } else {
                    stopPingTimer()
                    disableFullscreenMode()
                    resetOrientationToSensor()
                    binding.settingsPanel.visibility = View.VISIBLE
                    binding.settingsButton.visibility = View.GONE
                    binding.statusBar.visibility = View.GONE
                    val mode = prefs.connectionMode
                    val willTransition = mode == ConnectionMode.WIRELESS
                    android.util.Log.i(
                        "MainActivity",
                        "onConnectionStatus(false) — mode=$mode, willTransition=$willTransition",
                    )
                    if (mode == ConnectionMode.WIRELESS) {
                        // Don't restart checklist (it conflicts with wireless on Mac).
                        // Tell wireless controller to show the idle/reconnect UI.
                        wirelessController.onStreamDisconnected()
                        lostEntry?.let(::startReconnect)
                    } else {
                        log("📋 Restarting checklist updates")
                        startChecklistUpdates()
                    }
                }
            }
        }

        streamClient?.onBitDepthSelected = { depth ->
            // Runs before display config. Drop the old decoder even at identical
            // dimensions, so an 8-bit fallback never reuses the Main10 session.
            runOnUiThread {
                if (videoDecoder?.bitDepth != depth) {
                    videoDecoder?.release()
                    videoDecoder = null
                }
            }
        }

        streamClient?.onTargetFps = { fps ->
            handleTargetFps(fps)
        }

        streamClient?.onDisplaySize = { width, height, rotation ->
            applyDisplayConfiguration(width, height, rotation)
        }

        streamClient?.onStats = { fps, mbps ->
            publishStreamStats(fps, mbps)
        }
    }

    /** Use the full presentation area, never the previous stream's letterboxed SurfaceView. */
    private fun availableRendererSize(): Pair<Int, Int> {
        val parent = binding.surfaceView.parent as? View
        return RendererSizePolicy.resolve(
            parent?.width ?: 0, parent?.height ?: 0,
            resources.displayMetrics.widthPixels, resources.displayMetrics.heightPixels,
        )
    }

    private fun connectWireless(
        host: String,
        port: Int,
        token: ByteArray,
        deviceName: String,
        macName: String,
    ) {
        val (rendererWidth, rendererHeight) = availableRendererSize()
        val client = StreamClient(host, port, applicationContext, rendererWidth, rendererHeight)
        streamClient = client
        setupStreamClientCallbacks()
        // Retries follow each other, so a dead address must not hold one up for long.
        val connectTimeoutMs = if (reconnecting) 3000 else 5000
        lifecycleScope.launch(Dispatchers.IO) {
            val error =
                try {
                    log("Connecting wirelessly to $host:$port...")
                    // NOTE: onConnectSuccess is fired from the onConnectionStatus(true)
                    // listener right after handshake OK — not here. This call only
                    // returns when the receive loop exits, i.e. AFTER disconnect.
                    client.connectWireless(token, deviceName, connectTimeoutMs)
                    return@launch
                } catch (e: StreamClient.WirelessConnectError) {
                    e
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Exception) {
                    log("Wireless connect failed: ${e.message}")
                    StreamClient.WirelessConnectError.NetworkUnreachable
                }
            runOnUiThread {
                if (streamClient !== client) return@runOnUiThread // replaced or cancelled attempt
                val race = endpointRace
                val entry = pairedHostStorage.load()
                if (race != null && entry != null) {
                    applyRaceStep(entry, race.savedFailed(error))
                } else {
                    finishFailedAttempt(error)
                }
            }
        }
    }

    private fun connect(
        host: String,
        port: Int,
    ) {
        val (rendererWidth, rendererHeight) = availableRendererSize()
        lifecycleScope.launch(Dispatchers.IO) {
            try {
                log("Connecting to $host:$port...")

                streamClient =
                    StreamClient(
                        host,
                        port,
                        renderWidth = rendererWidth,
                        renderHeight = rendererHeight,
                    )
                setupTileCallbacks()
                streamClient?.onFrameReceived = { frameData, frameSize, timestamp, isKeyframe ->
                    val dec = videoDecoder
                    if (dec != null) {
                        dec.decode(frameData, frameSize, timestamp, isKeyframe)
                    } else {
                        streamClient?.releaseBuffer(frameData)
                    }
                }

                // Wire up buffer release callback for buffer pooling
                // When decode completes, buffer is returned to StreamClient's pool
                videoDecoder?.onFrameDecoded = { buffer ->
                    streamClient?.releaseBuffer(buffer)
                }
                videoDecoder?.onKeyframeRequired = { force, reason ->
                    streamClient?.requestKeyframe(force = force, reason = reason)
                }

                // Latency measurement via ping/pong
                streamClient?.onLatencyMeasured = { rttMs ->
                    publishLatency(rttMs)
                }

                streamClient?.onConnectionStatus = { connected ->
                    runOnUiThread {
                        if (!connected) resetStreamRenderer()
                        noteConnectionStatus(connected)
                        // Update connection state flag
                        isConnected = connected
                        streamWifiLock.set(connected && prefs.connectionMode == ConnectionMode.WIRELESS)

                        if (connected) {
                            updateStatus("Connected - Streaming active")
                        } else {
                            updateStatus("Disconnected")
                        }

                        binding.connectButton.isEnabled = !connected
                        binding.disconnectButton.isEnabled = connected

                        // Update status indicator color
                        binding.statusIndicator.setBackgroundResource(
                            if (connected) {
                                android.R.color.holo_green_light
                            } else {
                                android.R.color.holo_red_light
                            },
                        )

                        if (connected) {
                            // Start periodic ping for latency measurement
                            startPingTimer()

                            // Stop checklist updates when connected (prevents socket conflicts)
                            stopChecklistUpdates()

                            // Enter fullscreen mode when connected
                            enableFullscreenMode()
                            preferHighestDisplayRefreshRate()

                            binding.settingsPanel.visibility = View.GONE
                            binding.settingsButton.visibility = View.VISIBLE
                            restoreSettingsButtonPosition()
                            updateOverlayVisibility(prefs.showStatsOverlay)
                        } else {
                            // Stop ping timer
                            stopPingTimer()

                            // Exit fullscreen mode when disconnected
                            disableFullscreenMode()

                            // Reset to follow device sensor when disconnected
                            resetOrientationToSensor()

                            binding.settingsPanel.visibility = View.VISIBLE
                            binding.settingsButton.visibility = View.GONE
                            binding.statusBar.visibility = View.GONE

                            // Restart checklist updates immediately
                            log("📋 Restarting checklist updates")
                            startChecklistUpdates()
                        }
                    }
                }

                streamClient?.onBitDepthSelected = { depth ->
            // Runs before display config. Drop the old decoder even at identical
            // dimensions, so an 8-bit fallback never reuses the Main10 session.
            runOnUiThread {
                if (videoDecoder?.bitDepth != depth) {
                    videoDecoder?.release()
                    videoDecoder = null
                }
            }
        }

        streamClient?.onTargetFps = { fps ->
                    handleTargetFps(fps)
                }

                streamClient?.onDisplaySize = { width, height, rotation ->
                    applyDisplayConfiguration(width, height, rotation)
                }

                streamClient?.onStats = { fps, mbps ->
                    publishStreamStats(fps, mbps)
                }

                streamClient?.connect()
            } catch (e: Exception) {
                val errorMessage =
                    when {
                        e.message?.contains("ECONNREFUSED") == true -> {
                            "Mac server is not running.\n\nPlease start Side Screen.app on your Mac first."
                        }

                        e.message?.contains("Network is unreachable") == true -> {
                            "Cannot reach Mac.\n\n" +
                                "Make sure both devices are connected via USB cable and ADB reverse is configured."
                        }

                        e.message?.contains("timeout") == true -> {
                            "Connection timeout.\n\nCheck if Mac firewall is blocking port $port."
                        }

                        else -> {
                            "Connection failed: ${e.message}\n\n" +
                                "Try:\n• Start Side Screen.app on Mac\n" +
                                "• Check USB connection\n• Run: adb reverse tcp:$port tcp:$port"
                        }
                    }
                updateStatus("Connection failed")
                showError(errorMessage)
            }
        }
    }

    private fun disconnect() {
        expectedDisconnect = true
        endReconnect()
        reconnectPolicy.reset()
        stopPingTimer()
        streamWifiLock.set(false)
        streamClient?.disconnect()
        resetStreamRenderer()
        log("Disconnected")
    }

    private fun handleTargetFps(fps: Int) {
        hostTargetFps = fps
        restoreHighRefreshRate("host target announced")
    }

    private fun restoreHighRefreshRate(reason: String) {
        runOnUiThread {
            preferHighestDisplayRefreshRate()
            binding.surfaceView.postInvalidateOnAnimation()
            mainDiag("High refresh requested ($reason)")
        }
    }

    private fun publishStreamStats(
        fps: Double,
        mbps: Double,
    ) {
        val nowNs = System.nanoTime()
        val shouldPublish =
            synchronized(monitorUpdateLock) {
                if (lastStatsUiUpdateNs > 0L &&
                    nowNs >= lastStatsUiUpdateNs &&
                    nowNs - lastStatsUiUpdateNs < MONITOR_UPDATE_INTERVAL_NS
                ) {
                    false
                } else {
                    lastStatsUiUpdateNs = nowNs
                    true
                }
            }
        if (!shouldPublish) return

        runOnUiThread {
            binding.fpsText.text = String.format(Locale.US, "%.1f", fps)
            binding.bitrateText.text = String.format(Locale.US, "%.1f Mbps", mbps)
        }
    }

    private fun publishLatency(rttMs: Double) {
        val nowNs = System.nanoTime()
        val shouldPublish =
            synchronized(monitorUpdateLock) {
                if (lastLatencyUiUpdateNs > 0L &&
                    nowNs >= lastLatencyUiUpdateNs &&
                    nowNs - lastLatencyUiUpdateNs < MONITOR_UPDATE_INTERVAL_NS
                ) {
                    false
                } else {
                    lastLatencyUiUpdateNs = nowNs
                    true
                }
            }
        if (!shouldPublish) return

        runOnUiThread {
            binding.latencyText.text = String.format(Locale.US, "%.1f ms", rttMs)
        }
    }

    private fun startPingTimer() {
        stopPingTimer()
        pingJob =
            lifecycleScope.launch(Dispatchers.IO) {
                while (true) {
                    // Four samples per second lets the host react to Wi-Fi
                    // queue growth before it becomes visible input lag.
                    kotlinx.coroutines.delay(250)
                    streamClient?.sendPing()
                }
            }
    }

    private fun stopPingTimer() {
        pingJob?.cancel()
        pingJob = null
    }

    private fun cleanup() {
        try {
            disconnect()
            videoDecoder?.release()
            videoDecoder = null

            // Release wake lock safely
            try {
                if (wakeLock?.isHeld == true) {
                    wakeLock?.release()
                }
            } catch (e: Exception) {
                // Ignore wake lock release errors
            }
            wakeLock = null
            log("🎮 Performance mode DISABLED")
        } catch (e: Exception) {
            log("⚠️ Cleanup error: ${e.message}")
        }
    }

    private fun handleTouch(
        view: View,
        event: MotionEvent,
    ) {
        val x = event.x / view.width.toFloat()
        val y = event.y / view.height.toFloat()
        val pointerCount = event.pointerCount.coerceAtMost(2)

        var x2 = 0f
        var y2 = 0f
        if (pointerCount >= 2) {
            x2 = event.getX(1) / view.width.toFloat()
            y2 = event.getY(1) / view.height.toFloat()
        }

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                inputPredictor.reset()
                inputPredictor.addSample(x, y)
                streamClient?.sendTouch(x, y, 0, pointerCount, x2, y2)
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                streamClient?.sendTouch(x, y, 0, pointerCount, x2, y2)
            }

            MotionEvent.ACTION_MOVE -> {
                if (pointerCount == 1) {
                    inputPredictor.addSample(x, y)
                    val (px, py) = inputPredictor.predictPosition(12f)
                    streamClient?.sendTouch(px, py, 1, 1)
                } else {
                    streamClient?.sendTouch(x, y, 1, pointerCount, x2, y2)
                }
            }

            MotionEvent.ACTION_UP -> {
                inputPredictor.reset()
                streamClient?.sendTouch(x, y, 2, 1)
            }

            MotionEvent.ACTION_POINTER_UP -> {
                streamClient?.sendTouch(x, y, 2, pointerCount, x2, y2)
            }

            MotionEvent.ACTION_CANCEL -> {
                inputPredictor.reset()
                streamClient?.sendTouch(x, y, 2, 1)
            }
        }
    }

    /**
     * Apply rotation by changing the Activity's screen orientation
     * This provides proper fullscreen portrait/landscape support
     */
    private fun applyRotation(rotation: Int) {
        requestedOrientation =
            when (rotation) {
                90 -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                180 -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
                270 -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT
                else -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE // 0°
            }

        // Reset SurfaceView transform (orientation change handles rotation)
        binding.surfaceView.apply {
            this.rotation = 0f
            scaleX = 1f
            scaleY = 1f
        }

        // ConstraintSet handles orientation changes automatically
        // No need for postDelayed positioning

        log(
            "🔄 Orientation: ${when (rotation) {
                90 -> "Portrait"
                180 -> "Landscape (flipped)"
                270 -> "Portrait (flipped)"
                else -> "Landscape"
            }}",
        )
    }

    /**
     * Reset orientation to follow device sensor (when disconnected)
     */
    private fun resetOrientationToSensor() {
        requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR
    }

    private fun log(message: String) {
        runOnUiThread {
            val current = binding.logText.text.toString()
            val lines = current.split("\n").takeLast(5)
            binding.logText.text = (lines + message).joinToString("\n")
        }
    }

    override fun onResume() {
        super.onResume()
        inForeground = true
        if (reconnecting && !reconnectAttemptRunning) {
            reconnectPolicy.restartWindow(SystemClock.elapsedRealtime())
            scheduleReconnect()
        }
        if (::wirelessController.isInitialized) wirelessController.onForeground()
    }

    override fun onPause() {
        inForeground = false
        if (::wirelessController.isInitialized) wirelessController.onBackground()
        super.onPause()
    }

    override fun onDestroy() {
        if (::wirelessController.isInitialized) wirelessController.onBackground()
        teardownTiles()
        bleResolution?.cancel()
        bleResolution = null
        super.onDestroy()
        stopChecklistUpdates()
        cleanup()
    }

    // ==================== Connection Checklist ====================

    private fun startChecklistUpdates() {
        // Stop any existing runnable first to prevent duplicates
        checklistRunnable?.let {
            checklistHandler.removeCallbacks(it)
        }

        checklistRunnable =
            object : Runnable {
                override fun run() {
                    updateChecklist()
                    checklistHandler.postDelayed(this, 2000) // Update every 2 seconds
                }
            }
        checklistHandler.post(checklistRunnable!!)
    }

    private fun stopChecklistUpdates() {
        checklistRunnable?.let {
            checklistHandler.removeCallbacks(it)
            checklistRunnable = null
        }
    }

    private fun updateChecklist() {
        // Skip if connected (to prevent socket conflicts)
        if (isConnected || !lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)) return

        // Check Developer Mode (if we can run this app with USB debugging, dev mode is enabled)
        val isDeveloperModeEnabled =
            Settings.Secure.getInt(
                contentResolver,
                Settings.Global.DEVELOPMENT_SETTINGS_ENABLED,
                0,
            ) == 1
        updateChecklistItem(binding.checkDeveloperMode, isDeveloperModeEnabled)

        // Check USB Debugging (ADB enabled)
        val isAdbEnabled =
            Settings.Secure.getInt(
                contentResolver,
                Settings.Global.ADB_ENABLED,
                0,
            ) == 1
        updateChecklistItem(binding.checkUsbDebugging, isAdbEnabled)

        // Check USB connected (check if any USB device is connected)
        val usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
        val isUsbConnected = usbManager.deviceList.isNotEmpty() || isCharging()
        updateChecklistItem(binding.checkUsbConnected, isUsbConnected)

        // Check Mac Server (try to connect to port)
        lifecycleScope.launch(Dispatchers.IO) {
            // Double-check connection state before socket test
            if (isConnected) return@launch

            val port =
                binding.portInput.text
                    .toString()
                    .toIntOrNull() ?: 54321
            val isServerRunning = checkServerRunning("127.0.0.1", port)
            runOnUiThread {
                // Final check before updating UI
                if (isConnected) return@runOnUiThread

                updateChecklistItem(binding.checkMacServer, isServerRunning)

                // Update main status indicator based on all checklist items
                val allReady = isDeveloperModeEnabled && isAdbEnabled && isUsbConnected && isServerRunning
                updateMainStatus(allReady)
            }
        }
    }

    private fun updateMainStatus(allReady: Boolean) {
        binding.statusIndicator.setBackgroundResource(
            if (allReady) {
                R.drawable.status_indicator_green
            } else {
                R.drawable.status_indicator_red
            },
        )
        binding.statusText.text = if (allReady) "Ready to connect" else "Not ready to connect"
    }

    private fun updateChecklistItem(
        indicator: View,
        isOk: Boolean,
    ) {
        indicator.setBackgroundResource(
            if (isOk) {
                R.drawable.status_indicator_green
            } else {
                R.drawable.status_indicator_red
            },
        )
    }

    private fun isCharging(): Boolean {
        val intentFilter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
        val batteryStatus = registerReceiver(null, intentFilter)
        val status = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_STATUS, -1) ?: -1
        return status == android.os.BatteryManager.BATTERY_STATUS_CHARGING ||
            status == android.os.BatteryManager.BATTERY_STATUS_FULL
    }

    /**
     * Check if Mac server is actually running (not just ADB reverse)
     *
     * Problem: When `adb reverse tcp:8888 tcp:8888` is active, ADB daemon listens on port 8888.
     * A simple socket connect will succeed to ADB daemon, not the actual Mac server.
     *
     * Solution: After connecting, try to read data with a short timeout.
     * Mac server sends display config (type=1) immediately upon connection.
     * ADB daemon doesn't send anything, so read will timeout → false.
     */
    private fun checkServerRunning(
        host: String,
        port: Int,
    ): Boolean {
        var socket: Socket? = null
        return try {
            socket = Socket()
            socket.connect(InetSocketAddress(host, port), 300) // 300ms connect timeout
            socket.soTimeout = 200 // 200ms read timeout

            // Try to read - Mac server sends display config immediately
            // ADB daemon doesn't send anything, so read will timeout
            val input = socket.getInputStream()
            val firstByte = input.read() // Blocks up to soTimeout

            // If we got data (>= 0), it's the real Mac server
            // -1 means EOF (connection closed), anything else is data
            firstByte >= 0
        } catch (e: Exception) {
            // Timeout, connection refused, or other error = server not running
            false
        } finally {
            try {
                socket?.close()
            } catch (e: Exception) {
                // ignore
            }
        }
    }

    companion object {
        private const val MONITOR_UPDATE_INTERVAL_NS = 1_000_000_000L
        private const val BLE_LOOKUP_INTERVAL_MS = 10_000L

        /** The last one repeats: the hardware may be busy with another app for a while. */
        private val DECODER_RETRY_DELAYS_MS = longArrayOf(250, 1_000, 3_000)
    }
}

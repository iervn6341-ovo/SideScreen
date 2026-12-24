package com.sidescreen.app

import android.app.Activity
import android.content.Intent
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import com.google.android.material.textfield.TextInputLayout
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import androidx.core.widget.doAfterTextChanged
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * Five-state UI machine for the Wireless tab on Android.
 *
 *   ① first-time → ② scanning (QRScannerActivity) → ③ connected
 *                                         ↘ ④ token mismatch / re-pair
 *   ⓹ permission denied permanently
 */
class WirelessTabController(
    private val activity: Activity,
    private val views: Views,
    private val storage: PairedHostStorage,
    private val cameraPerm: CameraPermissionManager,
    private val onConnectRequested: (
        host: String,
        port: Int,
        token: ByteArray,
        deviceName: String,
        macName: String,
    ) -> Unit,
    private val onReconnectRequested: (PairedHostStorage.Entry) -> Unit,
) {
    data class Views(
        val connecting: View,
        val firstTime: View,
        val connected: View,
        val pairedIdle: View,
        val repair: View,
        val permDenied: View,
        val manualConnection: View,
        val scanButton: Button,
        val rescanButton: Button,
        val disconnectButton: Button,
        val forgetButton: Button,
        val reconnectButton: Button,
        val idleForgetButton: Button,
        val openSettingsButton: Button,
        val manualConnectButton: Button,
        val manualHostLayout: TextInputLayout,
        val manualPortLayout: TextInputLayout,
        val manualHostInput: EditText,
        val manualPortInput: EditText,
        val manualConnectionHint: TextView,
        val connectedMacName: TextView,
        val connectedMacIp: TextView,
        val connectingLabel: TextView,
        val connectingSubtitle: TextView,
        val idleMacName: TextView,
        val idleMacIp: TextView,
        val repairTitle: TextView,
        val repairMessage: TextView,
        val discoveryPanel: View,
        val discoveryStatus: TextView,
        val discoveryResults: LinearLayout,
        val discoveryRefresh: Button,
    )

    enum class State { FIRST_TIME, CONNECTING, CONNECTED, PAIRED_IDLE, REPAIR_NEEDED, PERM_DENIED }

    private var state: State = State.FIRST_TIME
    private var pendingManualEndpoint: WirelessEndpoint.Parsed? = null
    private var pendingLanSelection: LanServiceEndpoint? = null
    private val lanBrowser = LanServiceBrowser(activity)
    private var visible = false
    private var foreground = false
    private var browsing = false
    private var nearbyEndpoints: List<LanServiceEndpoint> = emptyList()
    private var manualExpanded = false
    private var manualToggle: Button? = null
    private val codeClient = CodePairingClient()
    private var codeJob: Job? = null
    private var codeDialog: androidx.appcompat.app.AlertDialog? = null

    fun bind() {
        val parent = views.manualConnection.parent as LinearLayout
        manualToggle = com.google.android.material.button.MaterialButton(activity).apply {
            text = "Manual connection…"
            setOnClickListener { manualExpanded = !manualExpanded; transition(state) }
        }
        parent.addView(manualToggle, parent.indexOfChild(views.manualConnection), LinearLayout.LayoutParams(-1, -2))
        views.scanButton.setOnClickListener { pendingLanSelection = null; pendingManualEndpoint = null; triggerScan() }
        views.rescanButton.setOnClickListener { pendingLanSelection = null; pendingManualEndpoint = null; triggerScan() }
        views.discoveryRefresh.setOnClickListener { startLanSearch() }
        views.openSettingsButton.setOnClickListener { cameraPerm.openAppSettings() }
        views.forgetButton.setOnClickListener {
            storage.clear()
            transition(State.FIRST_TIME)
        }
        views.idleForgetButton.setOnClickListener {
            storage.clear()
            transition(State.FIRST_TIME)
        }
        views.reconnectButton.setOnClickListener {
            val entry =
                storage.load() ?: run {
                    transition(State.FIRST_TIME)
                    return@setOnClickListener
                }
            showConnecting("Finding ${entry.macName}", "Checking its current address over Bluetooth…")
            onReconnectRequested(entry)
        }
        views.manualConnectButton.setOnClickListener { connectManually() }
    }

    /**
     * Called when the TCP stream goes down (user tapped Disconnect, network drop, etc).
     * Move the UI to a clean "paired but idle" state showing the Mac info + Reconnect button.
     */
    fun onStreamDisconnected() {
        android.util.Log.i(
            "WirelessTabController",
            "onStreamDisconnected called, current state=$state, storage entry exists=${storage.load() != null}",
        )
        val entry =
            storage.load() ?: run {
                transition(State.FIRST_TIME)
                return
            }
        views.idleMacName.text = entry.macName
        views.idleMacIp.text = "${entry.host}:${entry.port}"
        transition(State.PAIRED_IDLE)
    }

    private fun transition(next: State) {
        android.util.Log.i("WirelessTabController", "transition $state → $next")
        state = next
        views.connecting.visibility = if (next == State.CONNECTING) View.VISIBLE else View.GONE
        views.firstTime.visibility = if (next == State.FIRST_TIME) View.VISIBLE else View.GONE
        views.connected.visibility = if (next == State.CONNECTED) View.VISIBLE else View.GONE
        views.pairedIdle.visibility = if (next == State.PAIRED_IDLE) View.VISIBLE else View.GONE
        views.repair.visibility = if (next == State.REPAIR_NEEDED) View.VISIBLE else View.GONE
        views.permDenied.visibility = if (next == State.PERM_DENIED) View.VISIBLE else View.GONE
        views.manualConnection.visibility =
            if (manualExpanded && next in setOf(State.FIRST_TIME, State.PAIRED_IDLE, State.REPAIR_NEEDED, State.PERM_DENIED)) {
                View.VISIBLE
            } else {
                View.GONE
            }
        manualToggle?.visibility = if (next == State.CONNECTING || next == State.CONNECTED) View.GONE else View.VISIBLE
        refreshManualConnection()
        updateLanSearch()
    }

    fun onForeground() { foreground = true; updateLanSearch() }
    fun onBackground() { foreground = false; dismissCodePairing(); updateLanSearch() }
    fun hide() { visible = false; dismissCodePairing(); updateLanSearch() }
    private fun dismissCodePairing() {
        codeJob?.cancel(); codeJob = null; codeClient.cancel()
        codeDialog?.dismiss(); codeDialog = null
    }

    private fun updateLanSearch() {
        val show = visible && state != State.CONNECTED
        views.discoveryPanel.visibility = if (show) View.VISIBLE else View.GONE
        renderDevices()
        views.discoveryRefresh.isEnabled = state != State.CONNECTING
        if (show && foreground && state != State.CONNECTING) {
            if (!browsing) startLanSearch()
        } else {
            lanBrowser.stop()
            browsing = false
        }
    }

    private fun startLanSearch() {
        if (!visible || !foreground || state == State.CONNECTING) return
        browsing = true
        lanBrowser.start { endpoints, status ->
            views.discoveryStatus.text = status
            nearbyEndpoints = endpoints
            renderDevices()
        }
    }

    private fun renderDevices() {
        views.discoveryResults.removeAllViews()
        fun label(text: String) {
            views.discoveryResults.addView(TextView(activity).apply { this.text = text; setTextColor(android.graphics.Color.LTGRAY); setPadding(0, 16, 0, 8) })
        }
        fun button(text: String, action: () -> Unit) {
            views.discoveryResults.addView(com.google.android.material.button.MaterialButton(activity).apply {
                this.text = text; isAllCaps = false; isEnabled = state != State.CONNECTING
                setOnClickListener { action() }
            }, LinearLayout.LayoutParams(-1, -2))
        }
        val saved = storage.loadAll()
        if (saved.isNotEmpty()) {
            label("Saved Macs")
            saved.forEach { entry -> button(entry.macName) {
                storage.save(entry)
                showConnecting("Finding ${entry.macName}", "Checking its current address over Bluetooth…")
                onReconnectRequested(entry)
            } }
        }
        label("Nearby available devices")
        nearbyEndpoints.forEach { endpoint -> button(endpoint.label) {
            val known = saved.firstOrNull { endpoint.matchesPairing(it.token, it.port) }
            if (known != null) {
                // Reconnect through the saved/authenticated endpoint, never send
                // a saved token directly to an untrusted discovery address.
                storage.save(known)
                showConnecting("Finding ${known.macName}", "Checking its current address over Bluetooth…")
                onReconnectRequested(known)
            } else {
                pendingManualEndpoint = null; pendingLanSelection = endpoint
                choosePairingMethod(endpoint)
            }
        } }
    }

    private fun choosePairingMethod(endpoint: LanServiceEndpoint) {
        if (endpoint.codePort == null) {
            Toast.makeText(activity, "Scan the QR for ${endpoint.label} to pair once", Toast.LENGTH_LONG).show()
            triggerScan()
            return
        }
        MaterialAlertDialogBuilder(activity).setTitle(endpoint.label)
            .setItems(arrayOf("Enter 6-digit pairing code", "Scan QR Code")) { _, which ->
                if (which == 0) showCodePairing(endpoint) else triggerScan()
            }.setNegativeButton("Cancel", null).show()
    }

    private fun showCodePairing(endpoint: LanServiceEndpoint) {
        dismissCodePairing()
        val scope = (activity as? LifecycleOwner)?.lifecycleScope ?: return
        val inputLayout = TextInputLayout(activity).apply {
            hint = "6-digit pairing code"
            helperText = "On the Mac: Wireless → Generate New Code"
            setPadding(24, 16, 24, 8)
        }
        val input = com.google.android.material.textfield.TextInputEditText(inputLayout.context).apply {
            inputType = android.text.InputType.TYPE_CLASS_NUMBER
            keyListener = android.text.method.DigitsKeyListener.getInstance("0123456789")
            filters = arrayOf(android.text.InputFilter.LengthFilter(6))
            setSingleLine()
        }
        inputLayout.addView(input)
        val dialog = MaterialAlertDialogBuilder(activity).setTitle("Pair with ${endpoint.label}")
            .setView(inputLayout).setPositiveButton("Pair", null).setNegativeButton("Cancel", null)
            .setNeutralButton("Scan QR Code") { _, _ -> triggerScan() }.create()
        codeDialog = dialog
        dialog.setOnDismissListener {
            codeJob?.cancel(); codeJob = null; codeClient.cancel()
            if (codeDialog === dialog) codeDialog = null
        }
        dialog.setOnShowListener {
            val button = dialog.getButton(android.content.DialogInterface.BUTTON_POSITIVE)
            button.isEnabled = false
            input.doAfterTextChanged {
                inputLayout.error = null
                button.isEnabled = CodePairingProtocol.validCode(it.toString()) && codeJob?.isActive != true
            }
            button.setOnClickListener {
                val code = input.text?.toString().orEmpty()
                if (!CodePairingProtocol.validCode(code)) return@setOnClickListener
                inputLayout.error = null; button.isEnabled = false; button.text = "Pairing…"
                codeJob = scope.launch {
                    try {
                        val entry = codeClient.pair(endpoint, code)
                        if (codeDialog !== dialog || !foreground || !visible) return@launch
                        codeJob = null; dialog.dismiss()
                        pendingLanSelection = null; pendingManualEndpoint = null
                        storage.save(entry); populateManualEndpoint(entry.host, entry.port)
                        showConnecting("Connecting to ${entry.macName}", "Paired with code")
                        attemptAutoConnect(entry)
                    } catch (_: CancellationException) {
                    } catch (error: Exception) {
                        if (codeDialog === dialog) {
                            inputLayout.error = when ((error as? CodePairingClient.Failure)?.reason) {
                                "unavailable" -> "Generate a pairing code on the Mac first."
                                "expired" -> "Code expired. Generate a new code on the Mac."
                                "locked" -> "Too many attempts. Generate a new code on the Mac."
                                "rejected" -> "Incorrect or already used code. Check the Mac code and try again."
                                else -> "Couldn't verify pairing. Check the Mac and network, then try a new code."
                            }
                            button.text = "Pair"; button.isEnabled = CodePairingProtocol.validCode(input.text.toString())
                        }
                    }
                }
            }
        }
        dialog.show()
    }

    /**
     * Called when the Wireless tab becomes visible. Decides initial state based on
     * cached host + camera permission state.
     *
     * No auto-connect: even when a cached pairing exists, the user must press
     * the Reconnect button to actually start a connection. Auto-connect was
     * confusing because it could run silently while the user toggled tabs.
     */
    fun show() {
        visible = true
        val entry = storage.load()
        when {
            entry != null -> {
                views.idleMacName.text = entry.macName
                views.idleMacIp.text = "${entry.host}:${entry.port}"
                transition(State.PAIRED_IDLE)
            }
            cameraPerm.isPermanentlyDenied() -> transition(State.PERM_DENIED)
            else -> transition(State.FIRST_TIME)
        }
    }

    fun onScanResult(url: String) {
        val parsed = PairingURL.parse(url) ?: return
        val selected = pendingLanSelection
        if (selected != null && !selected.matchesPairing(parsed.token, parsed.port)) {
            Toast.makeText(activity, "This QR belongs to another Mac or display. Select the Mac again or scan its matching QR.", Toast.LENGTH_LONG).show()
            pendingLanSelection = null
            return
        }
        // Discovery records are public. Use the QR's endpoint when authorizing
        // a new Mac, so a spoofed advertisement cannot redirect its pairing token.
        val endpoint = pendingManualEndpoint ?: WirelessEndpoint.Parsed(parsed.host, parsed.port)
        pendingManualEndpoint = null
        pendingLanSelection = null
        val deviceName = (android.os.Build.MODEL ?: "Android").take(64)
        storage.save(PairedHostStorage.Entry(endpoint.host, endpoint.port, parsed.token, parsed.macName))
        populateManualEndpoint(endpoint.host, endpoint.port)
        showConnecting("Connecting to ${parsed.macName}", "${endpoint.host}:${endpoint.port}")
        onConnectRequested(endpoint.host, endpoint.port, parsed.token, deviceName, parsed.macName)
    }

    fun onConnectError(error: StreamClient.WirelessConnectError) {
        val cached = storage.load()
        when (error) {
            is StreamClient.WirelessConnectError.NetworkUnreachable -> {
                views.repairTitle.text = "⚠ Couldn't reach Mac"
                views.repairMessage.text =
                    if (cached != null) {
                        "No response from ${cached.macName} at ${cached.host}:${cached.port}.\n\n" +
                            "The Mac may have switched WiFi networks, changed its port, or is not " +
                            "running. Open SideScreen on the Mac and scan the new QR to re-pair."
                    } else {
                        "No response from your Mac. Make sure both devices are on the same WiFi " +
                            "and the Mac app is running, then scan the QR again."
                    }
                transition(State.REPAIR_NEEDED)
            }
            is StreamClient.WirelessConnectError.TokenRejected -> {
                Toast.makeText(
                    activity,
                    "Pairing token missing or rejected. Scan the Mac QR code once to reconnect.",
                    Toast.LENGTH_LONG,
                ).show()
                views.repairTitle.text = "⚠ Re-pair required"
                views.repairMessage.text =
                    if (cached != null) {
                        "${cached.macName} reset its pairing token (e.g. Reset Token clicked, or " +
                            "reinstalled). Scan the new QR to pair again."
                    } else {
                        "The Mac reset its pairing token. Scan the new QR to pair again."
                    }
                transition(State.REPAIR_NEEDED)
            }
            is StreamClient.WirelessConnectError.ProtocolError -> {
                views.repairTitle.text = "⚠ Connection error"
                views.repairMessage.text = "Couldn't complete the secure handshake with the Mac. Scan the QR again."
                transition(State.REPAIR_NEEDED)
            }
        }
    }

    private fun showConnecting(
        title: String,
        subtitle: String,
    ) {
        views.connectingLabel.text = title
        views.connectingSubtitle.text = subtitle
        transition(State.CONNECTING)
    }

    fun onConnectSuccess(
        macName: String,
        ip: String,
    ) {
        views.connectedMacName.text = macName
        views.connectedMacIp.text = ip
        transition(State.CONNECTED)
    }

    /** Continue reconnecting with either a BLE-refreshed or saved endpoint. */
    fun connectResolvedEntry(
        entry: PairedHostStorage.Entry,
        discoveredOverBle: Boolean,
    ) {
        storage.save(entry)
        populateManualEndpoint(entry.host, entry.port)
        views.idleMacIp.text = "${entry.host}:${entry.port}"
        val source = if (discoveredOverBle) "Found over Bluetooth" else "Using saved address"
        showConnecting("Connecting to ${entry.macName}", "$source · ${entry.host}:${entry.port}")
        attemptAutoConnect(entry)
    }

    fun onCameraPermissionResult(granted: Boolean) {
        if (granted) {
            // Re-evaluate; user just granted, jump straight into scanner.
            launchScanner()
        } else if (cameraPerm.isPermanentlyDenied()) {
            transition(State.PERM_DENIED)
        }
        // else: stay in current state; user can tap Scan again to re-prompt.
    }

    fun onScanCancelled() {
        pendingManualEndpoint = null
        pendingLanSelection = null
        refreshManualConnection()
    }

    private fun triggerScan() {
        if (cameraPerm.isPermanentlyDenied()) {
            transition(State.PERM_DENIED)
            return
        }
        if (!cameraPerm.isGranted()) {
            cameraPerm.request(REQ_CAMERA)
            return
        }
        launchScanner()
    }

    private fun launchScanner() {
        val intent = Intent(activity, QRScannerActivity::class.java)
        activity.startActivityForResult(intent, REQ_SCAN)
    }

    private fun attemptAutoConnect(entry: PairedHostStorage.Entry) {
        val deviceName = (android.os.Build.MODEL ?: "Android").take(64)
        onConnectRequested(entry.host, entry.port, entry.token, deviceName, entry.macName)
    }

    private fun refreshManualConnection() {
        val entry = storage.load()
        if (entry != null) {
            if (views.manualHostInput.text.isNullOrBlank()) {
                populateManualEndpoint(entry.host, entry.port)
            }
            views.manualConnectionHint.text =
                "Uses the secure pairing saved for ${entry.macName}. The address is remembered after connecting."
        } else {
            if (views.manualPortInput.text.isNullOrBlank()) {
                views.manualPortInput.setText(DEFAULT_WIRELESS_PORT.toString())
            }
            views.manualConnectionHint.text =
                "Enter the Mac address and tap Connect. The first connection will ask you to scan the QR once for its secure token."
        }
        // Never leave a visible primary action disabled without an actionable
        // explanation. A first-time tap validates the endpoint, then launches
        // the one-time secure pairing flow automatically.
        views.manualConnectButton.isEnabled = true
    }

    private fun populateManualEndpoint(
        host: String,
        port: Int,
    ) {
        views.manualHostInput.setText(host)
        views.manualPortInput.setText(port.toString())
    }

    private fun connectManually() {
        pendingLanSelection = null
        views.manualHostLayout.error = null
        views.manualPortLayout.error = null

        val endpoint = WirelessEndpoint.parse(
            views.manualHostInput.text?.toString().orEmpty(),
            views.manualPortInput.text?.toString().orEmpty(),
        )
        if (endpoint == null) {
            val fallbackPort = storage.load()?.port ?: DEFAULT_WIRELESS_PORT
            val hostValid =
                WirelessEndpoint.parse(
                    views.manualHostInput.text?.toString().orEmpty(),
                    fallbackPort.toString(),
                ) != null
            if (!hostValid) views.manualHostLayout.error = "Enter a valid IP address or hostname"
            if (views.manualPortInput.text?.toString()?.trim()?.toIntOrNull() !in 1..65535) {
                views.manualPortLayout.error = "Port must be 1–65535"
            }
            return
        }

        val entry = storage.load()
        if (entry == null) {
            pendingManualEndpoint = endpoint
            views.manualConnectionHint.text =
                "Scan the Mac QR once to authorize this address. Future connections will not need the camera."
            Toast.makeText(activity, "One-time secure pairing required", Toast.LENGTH_LONG).show()
            triggerScan()
            return
        }

        val updated = entry.copy(host = endpoint.host, port = endpoint.port)
        storage.save(updated)
        views.idleMacIp.text = "${updated.host}:${updated.port}"
        showConnecting("Connecting to ${updated.macName}", "${updated.host}:${updated.port}")
        attemptAutoConnect(updated)
    }

    companion object {
        const val REQ_SCAN = 1001
        const val REQ_CAMERA = 1002
        private const val DEFAULT_WIRELESS_PORT = 8888
    }
}

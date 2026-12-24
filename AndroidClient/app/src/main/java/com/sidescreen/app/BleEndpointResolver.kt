package com.sidescreen.app

import android.annotation.SuppressLint
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Resolves a previously paired Mac's current Wi-Fi endpoint.
 *
 * The scan is deliberately bounded and foreground-only. Failure is not fatal:
 * callers fall back to the endpoint saved during QR pairing.
 */
internal class BleEndpointResolver(context: Context) {
    private val appContext = context.applicationContext

    fun interface Cancellation {
        fun cancel()
    }

    @SuppressLint("MissingPermission")
    fun resolve(
        token: ByteArray,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
        completion: (BleDiscoveryProtocol.Endpoint?) -> Unit,
    ): Cancellation {
        val session = Session(token.copyOf(), timeoutMs, completion)
        session.start()
        return Cancellation { session.cancel() }
    }

    private inner class Session(
        private val token: ByteArray,
        private val timeoutMs: Long,
        private val completion: (BleDiscoveryProtocol.Endpoint?) -> Unit,
    ) {
        private val handler = Handler(Looper.getMainLooper())
        private val finished = AtomicBoolean(false)
        private val cancelled = AtomicBoolean(false)
        private val attemptedAddresses = ConcurrentHashMap.newKeySet<String>()
        private val gatts = ConcurrentHashMap<String, BluetoothGatt>()
        private val adapter = appContext.getSystemService(BluetoothManager::class.java)?.adapter
        private val scanner = adapter?.bluetoothLeScanner
        private val timeout = Runnable { finish(null) }

        private val scanCallback =
            object : ScanCallback() {
                override fun onScanResult(
                    callbackType: Int,
                    result: ScanResult,
                ) {
                    if (finished.get() || !attemptedAddresses.add(result.device.address)) return
                    connect(result)
                }

                override fun onBatchScanResults(results: MutableList<ScanResult>) {
                    results.forEach { onScanResult(ScanSettings.CALLBACK_TYPE_ALL_MATCHES, it) }
                }

                override fun onScanFailed(errorCode: Int) {
                    Log.w(TAG, "BLE endpoint scan failed: $errorCode")
                    finish(null)
                }
            }

        @SuppressLint("MissingPermission")
        fun start() {
            if (token.size != 32 || adapter?.isEnabled != true || scanner == null) {
                finish(null)
                return
            }

            val filter =
                ScanFilter.Builder()
                    .setServiceUuid(ParcelUuid.fromString(BleDiscoveryProtocol.SERVICE_UUID))
                    .build()
            val settings =
                ScanSettings.Builder()
                    .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                    .setCallbackType(ScanSettings.CALLBACK_TYPE_ALL_MATCHES)
                    .build()

            handler.postDelayed(timeout, timeoutMs)
            try {
                scanner.startScan(listOf(filter), settings, scanCallback)
                Log.i(TAG, "Looking for paired Mac over BLE")
            } catch (e: SecurityException) {
                Log.w(TAG, "BLE scan permission unavailable", e)
                finish(null)
            }
        }

        @SuppressLint("MissingPermission")
        private fun connect(result: ScanResult) {
            try {
                val gatt =
                    result.device.connectGatt(
                        appContext,
                        false,
                        gattCallback,
                        android.bluetooth.BluetoothDevice.TRANSPORT_LE,
                    )
                gatts[result.device.address] = gatt
            } catch (e: SecurityException) {
                Log.w(TAG, "BLE connect permission unavailable", e)
                finish(null)
            }
        }

        private val gattCallback =
            object : BluetoothGattCallback() {
                @SuppressLint("MissingPermission")
                override fun onConnectionStateChange(
                    gatt: BluetoothGatt,
                    status: Int,
                    newState: Int,
                ) {
                    if (finished.get()) {
                        closeGatt(gatt)
                        return
                    }
                    if (status == BluetoothGatt.GATT_SUCCESS && newState == BluetoothProfile.STATE_CONNECTED) {
                        if (!gatt.discoverServices()) closeGatt(gatt)
                    } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                        closeGatt(gatt)
                    }
                }

                @SuppressLint("MissingPermission")
                override fun onServicesDiscovered(
                    gatt: BluetoothGatt,
                    status: Int,
                ) {
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        closeGatt(gatt)
                        return
                    }
                    val characteristic = endpointCharacteristic(gatt)
                    if (characteristic == null || !gatt.readCharacteristic(characteristic)) {
                        closeGatt(gatt)
                    }
                }

                @Deprecated("Deprecated in API 33")
                @Suppress("DEPRECATION")
                override fun onCharacteristicRead(
                    gatt: BluetoothGatt,
                    characteristic: BluetoothGattCharacteristic,
                    status: Int,
                ) {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                        handleRead(gatt, characteristic.uuid, characteristic.value, status)
                    }
                }

                override fun onCharacteristicRead(
                    gatt: BluetoothGatt,
                    characteristic: BluetoothGattCharacteristic,
                    value: ByteArray,
                    status: Int,
                ) {
                    handleRead(gatt, characteristic.uuid, value, status)
                }
            }

        private fun endpointCharacteristic(gatt: BluetoothGatt): BluetoothGattCharacteristic? {
            val service =
                gatt.getService(UUID.fromString(BleDiscoveryProtocol.SERVICE_UUID)) ?: return null
            return service.getCharacteristic(UUID.fromString(BleDiscoveryProtocol.ENDPOINT_CHARACTERISTIC_UUID))
        }

        private fun handleRead(
            gatt: BluetoothGatt,
            uuid: UUID,
            value: ByteArray,
            status: Int,
        ) {
            if (
                status != BluetoothGatt.GATT_SUCCESS ||
                uuid != UUID.fromString(BleDiscoveryProtocol.ENDPOINT_CHARACTERISTIC_UUID)
            ) {
                closeGatt(gatt)
                return
            }

            val endpoint = BleDiscoveryProtocol.decodeAndVerify(value, token)
            if (endpoint != null) {
                Log.i(TAG, "Authenticated BLE endpoint ${endpoint.host}:${endpoint.port}")
                finish(endpoint)
            } else {
                // This is another SideScreen Mac, or the token was reset. Keep
                // scanning for a device that matches the saved QR pairing.
                closeGatt(gatt)
            }
        }

        @SuppressLint("MissingPermission")
        fun finish(endpoint: BleDiscoveryProtocol.Endpoint?) {
            if (!finished.compareAndSet(false, true)) return
            cleanUp()
            handler.post {
                if (!cancelled.get()) completion(endpoint)
            }
        }

        @SuppressLint("MissingPermission")
        fun cancel() {
            cancelled.set(true)
            if (!finished.compareAndSet(false, true)) return
            cleanUp()
        }

        @SuppressLint("MissingPermission")
        private fun cleanUp() {
            handler.removeCallbacks(timeout)
            try {
                scanner?.stopScan(scanCallback)
            } catch (_: SecurityException) {
            }
            gatts.values.toList().forEach(::closeGatt)
            gatts.clear()
        }

        @SuppressLint("MissingPermission")
        private fun closeGatt(gatt: BluetoothGatt) {
            gatts.entries.removeIf { it.value === gatt }
            runCatching { gatt.disconnect() }
            gatt.close()
        }
    }

    private companion object {
        const val TAG = "BleEndpointResolver"
        const val DEFAULT_TIMEOUT_MS = 3_000L
    }
}

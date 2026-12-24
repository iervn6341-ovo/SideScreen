package com.sidescreen.app

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicReference

internal class CodePairingClient {
    private val socket = AtomicReference<Socket?>()
    fun cancel() { runCatching { socket.getAndSet(null)?.close() } }
    class Failure(val reason: String) : Exception(reason)

    suspend fun pair(endpoint: LanServiceEndpoint, code: String): PairedHostStorage.Entry = withContext(Dispatchers.IO) {
        val cp = endpoint.codePort ?: throw Failure("unavailable")
        val connection = Socket(); socket.set(connection)
        try {
            currentCoroutineContext().ensureActive()
            connection.connect(InetSocketAddress(endpoint.host, cp), 4000)
            connection.soTimeout = 8000
            val input = DataInputStream(connection.getInputStream())
            val output = DataOutputStream(connection.getOutputStream())
            fun send(value: Map<String, String>) {
                val data = JSONObject(value).toString().toByteArray()
                require(data.size <= 4096); output.writeInt(data.size); output.write(data); output.flush()
            }
            fun receive(): Map<String, String> {
                val size = input.readInt(); require(size in 1..4096)
                val data = ByteArray(size); input.readFully(data)
                val json = JSONObject(data.toString(Charsets.UTF_8))
                require(json.getString("v") == "1")
                if (json.has("error")) throw Failure(json.getString("error"))
                return json.keys().asSequence().associateWith { json.getString(it) }
            }
            val attempt = CodePairingProtocol(code, endpoint.port, endpoint.pairingId)
            send(attempt.hello)
            val answer = attempt.answer(receive())
            currentCoroutineContext().ensureActive()
            send(answer)
            val grant = JSONObject(attempt.finish(receive()).toString(Charsets.UTF_8))
            val token = CodePairingProtocol.unhex(grant.getString("token"), 32)
            require(grant.getString("v") == "1" && grant.getString("port") == endpoint.port.toString())
            require(LanServiceEndpoint.pairingId(token) == endpoint.pairingId)
            val name = grant.getString("name"); require(name.isNotBlank() && name.toByteArray().size <= 256)
            val host = grant.getString("host")
            require(WirelessEndpoint.parse(host, endpoint.port.toString()) != null)
            PairedHostStorage.Entry(host, endpoint.port, token, name)
        } finally {
            socket.compareAndSet(connection, null); runCatching { connection.close() }
        }
    }
}

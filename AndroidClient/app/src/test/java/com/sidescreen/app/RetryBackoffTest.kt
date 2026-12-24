package com.sidescreen.app

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class RetryBackoffTest {
    @Test
    fun repeatedFailuresWaitLongerAndTheLastDelayRepeats() {
        val backoff = RetryBackoff(longArrayOf(100, 1_000), stableMs = 5_000)
        assertEquals(listOf(100L, 1_000L, 1_000L), List(3) { backoff.failed(0) })
        assertEquals(3, backoff.failures)
    }

    @Test
    fun onlyARunThatLastedStartsOver() {
        val backoff = RetryBackoff(longArrayOf(100, 1_000), stableMs = 5_000)
        backoff.failed(0)
        backoff.started(100)
        assertEquals(1_000L, backoff.failed(4_000))
        backoff.started(5_000)
        assertEquals(100L, backoff.failed(10_000))
        // The healthy run counts once, not for every later failed start.
        assertEquals(1_000L, backoff.failed(20_000))
    }

    @Test
    fun sessionThatKeepsFailingIsGivenUp() =
        runBlocking {
            var runs = 0
            val alive =
                keepSessionRunning(RetryBackoff(longArrayOf(0)), 3, { true }, { _, _ -> }, { 0 }) {
                    runs++
                    error("no network")
                }
            assertFalse(alive)
            assertEquals(4, runs)
        }

    @Test
    fun endingTheStreamIsNotAFailure() =
        runBlocking {
            var wanted = true
            var failures = 0
            val alive =
                keepSessionRunning(RetryBackoff(longArrayOf(0)), 3, { wanted }, { _, _ -> failures++ }, { 0 }) {
                    wanted = false
                    throw java.net.SocketException("Socket closed")
                }
            assertTrue(alive)
            assertEquals(0, failures)
        }

    /** The frozen picture: the socket dies, the sender does not know, the stream stays up. */
    @Test
    fun deadSocketIsReplacedAndVideoArrivesAgain() =
        runBlocking {
            val loopback = InetAddress.getLoopbackAddress()
            DatagramSocket(0, loopback).use { host ->
                host.soTimeout = 2_000
                val wanted = AtomicBoolean(true)
                val clientPorts = Collections.synchronizedList(mutableListOf<Int>())
                val received = Collections.synchronizedList(mutableListOf<Byte>())
                val sender =
                    thread {
                        // Answers each hello on its own port, as the Mac does.
                        for (video in 1..2) {
                            val hello = DatagramPacket(ByteArray(1), 1)
                            host.receive(hello)
                            clientPorts += hello.port
                            host.send(DatagramPacket(byteArrayOf(video.toByte()), 1, hello.socketAddress))
                        }
                    }
                val alive =
                    keepSessionRunning(RetryBackoff(longArrayOf(1)), 3, wanted::get, { _, _ -> }) {
                        DatagramSocket(0, loopback).use { socket ->
                            socket.soTimeout = 2_000
                            socket.send(DatagramPacket(ByteArray(1), 1, host.localSocketAddress))
                            val packet = DatagramPacket(ByteArray(1), 1)
                            while (wanted.get()) {
                                socket.receive(packet)
                                received += packet.data[0]
                                if (received.size == 1) socket.close() else wanted.set(false)
                            }
                        }
                    }
                sender.join(2_000)
                assertTrue(alive)
                assertEquals(listOf<Byte>(1, 2), received)
                assertNotEquals(clientPorts[0], clientPorts[1])
            }
        }
}

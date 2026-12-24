package com.sidescreen.app

import java.io.BufferedInputStream
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamTransportShutdownTest {
    @Test
    fun closingTransportsUnblocksReadersHoldingBufferedStreamLocks() {
        ServerSocket(0, 2, InetAddress.getLoopbackAddress()).use { server ->
            Socket(server.inetAddress, server.localPort).use { video ->
                server.accept().use {
                    Socket(server.inetAddress, server.localPort).use { control ->
                        server.accept().use {
                            DatagramSocket().use { udp ->
                                val readers = Executors.newFixedThreadPool(2)
                                val closer = Executors.newSingleThreadExecutor()
                                val started = CountDownLatch(2)
                                try {
                                    val reads = listOf(video, control).map { socket ->
                                        readers.submit {
                                            val input = BufferedInputStream(socket.getInputStream())
                                            // BufferedInputStream.read holds this monitor while
                                            // waiting for the server, which sends no data.
                                            synchronized(input) {
                                                started.countDown()
                                                runCatching { input.read() }
                                            }
                                        }
                                    }
                                    assertTrue(started.await(2, TimeUnit.SECONDS))
                                    closer.submit {
                                        closeStreamTransports(video, control, udp, listOf(readers))
                                    }.get(2, TimeUnit.SECONDS)
                                    reads.forEach { it.get(2, TimeUnit.SECONDS) }
                                    assertTrue(video.isClosed && control.isClosed && udp.isClosed)
                                } finally {
                                    video.close()
                                    control.close()
                                    readers.shutdownNow()
                                    closer.shutdownNow()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Test
    fun shutdownReturnsEvenWhenAWorkerCannotExitYet() {
        val worker = Executors.newSingleThreadExecutor()
        val caller = Executors.newSingleThreadExecutor()
        val started = CountDownLatch(1)
        val allowExit = CountDownLatch(1)
        try {
            worker.submit {
                started.countDown()
                while (allowExit.count > 0) {
                    try {
                        allowExit.await()
                    } catch (_: InterruptedException) {
                        // Model a vendor codec call that ignores interruption.
                    }
                }
            }
            assertTrue(started.await(2, TimeUnit.SECONDS))
            caller.submit {
                closeStreamTransports(null, null, null, listOf(worker))
            }.get(2, TimeUnit.SECONDS)
            assertTrue(worker.isShutdown)
            assertTrue(!worker.isTerminated)
        } finally {
            allowExit.countDown()
            worker.shutdownNow()
            caller.shutdownNow()
        }
    }
}

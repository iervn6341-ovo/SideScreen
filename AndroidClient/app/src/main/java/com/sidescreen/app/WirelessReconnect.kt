package com.sidescreen.app

/** Why a stream ended without the user asking for it. */
enum class StreamEnd {
    /** The Mac closed the connection: stopped, restarted, or gave the display to another device. */
    HOST_CLOSED,

    /** The network path died: read error, reset, or silence. */
    LINK_LOST,
}

/**
 * Decides when a dropped wireless stream reconnects on its own. Times are a
 * monotonic clock in milliseconds. Main thread only.
 */
internal class ReconnectPolicy {
    private var sessionStartedMs = 0L
    private var windowStartedMs: Long? = null
    private var attempts = 0

    val attemptCount: Int get() = attempts

    fun sessionStarted(nowMs: Long) {
        sessionStartedMs = nowMs
    }

    /** False when retrying would do harm; the user then decides. */
    fun shouldReconnect(end: StreamEnd, nowMs: Long): Boolean {
        val stable = nowMs - sessionStartedMs >= STABLE_SESSION_MS
        val wasAutomatic = windowStartedMs != null
        if (stable) reset()
        // Two devices paired to one display evict each other. The one whose
        // automatic reconnect was just closed by the Mac must back off.
        if (wasAutomatic && !stable && end == StreamEnd.HOST_CLOSED) {
            reset()
            return false
        }
        return true
    }

    /** Delay before the next attempt, or null once the retry window is over. */
    fun nextDelayMs(nowMs: Long): Long? {
        val started = windowStartedMs ?: nowMs.also { windowStartedMs = it }
        if (nowMs - started >= WINDOW_MS) return null
        return DELAYS_MS[attempts.coerceAtMost(DELAYS_MS.lastIndex)].also { attempts++ }
    }

    /** Time spent in the background must not use up the retry window. */
    fun restartWindow(nowMs: Long) {
        windowStartedMs = nowMs
        attempts = 0
    }

    fun reset() {
        windowStartedMs = null
        attempts = 0
    }

    companion object {
        const val STABLE_SESSION_MS = 15_000L
        const val WINDOW_MS = 60_000L
        private val DELAYS_MS = longArrayOf(300, 1_000, 2_000, 3_000, 5_000)
    }
}

/**
 * Counts pings sent without hearing anything from the Mac. Counting ticks, not
 * wall time, keeps an app that was frozen in the background from looking dead.
 */
internal class SilenceDetector(private val limitTicks: Int) {
    private var armed = false
    private var silentTicks = 0

    @Volatile private var heard = false

    /** Any thread, any traffic. */
    fun heard() {
        if (!heard) heard = true
    }

    /** One caller, at the ping interval. True once the link counts as dead. */
    fun tick(): Boolean {
        if (heard) {
            heard = false
            armed = true
            silentTicks = 0
            return false
        }
        // Until the Mac has said something, connect timeouts are in charge.
        if (!armed) return false
        return ++silentTicks >= limitTicks
    }
}

/**
 * Connects to the saved address while Bluetooth looks up the current one. The
 * saved attempt's failure is held back until the lookup has answered too.
 */
internal class EndpointRace<E : Any>(private val savedHost: String) {
    sealed class Step<out E> {
        object Wait : Step<Nothing>()

        data class Connect(val host: String) : Step<Nothing>()

        data class Fail<E>(val error: E) : Step<E>()
    }

    private var savedError: E? = null
    private var lookupDone = false

    fun savedFailed(error: E): Step<E> {
        if (lookupDone) return Step.Fail(error)
        savedError = error
        return Step.Wait
    }

    /** [host] is null when the lookup found nothing. */
    fun lookupFinished(host: String?): Step<E> {
        lookupDone = true
        if (host != null && host != savedHost) return Step.Connect(host)
        return savedError?.let { Step.Fail(it) } ?: Step.Wait
    }
}

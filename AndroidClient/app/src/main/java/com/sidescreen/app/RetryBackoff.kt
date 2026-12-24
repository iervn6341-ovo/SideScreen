package com.sidescreen.app

import kotlinx.coroutines.delay

/**
 * Spaces out attempts to bring back something that failed. A run that lasted
 * [stableMs] counts as healthy, so the next failure starts over with a short
 * delay. Times are a monotonic clock in milliseconds. Not thread safe.
 */
internal class RetryBackoff(
    private val delaysMs: LongArray = longArrayOf(100, 300, 1_000, 2_000, 3_000),
    private val stableMs: Long = 5_000,
) {
    private var startedMs: Long? = null

    /** Failures in a row, without a healthy run in between. */
    var failures = 0
        private set

    fun started(nowMs: Long) {
        startedMs = nowMs
    }

    /** The run ended or never started. Returns the wait before the next one. */
    fun failed(nowMs: Long): Long {
        if (startedMs?.let { nowMs - it >= stableMs } == true) failures = 0
        startedMs = null
        return delaysMs[failures.coerceAtMost(delaysMs.lastIndex)].also { failures++ }
    }
}

/**
 * Runs the blocking [session] again whenever it throws, for as long as it is
 * wanted. False when it failed more than [maxFailures] times in a row.
 */
internal suspend fun keepSessionRunning(
    backoff: RetryBackoff,
    maxFailures: Int,
    isWanted: () -> Boolean,
    onFailure: (error: Exception, retryInMs: Long) -> Unit,
    nowMs: () -> Long = { System.nanoTime() / 1_000_000 },
    session: () -> Unit,
): Boolean {
    while (isWanted()) {
        backoff.started(nowMs())
        val error =
            try {
                session()
                return true
            } catch (e: Exception) {
                e
            }
        // Closing the socket is how a finished stream stops its session.
        if (!isWanted()) return true
        val retryInMs = backoff.failed(nowMs())
        if (backoff.failures > maxFailures) return false
        onFailure(error, retryInMs)
        delay(retryInMs)
    }
    return true
}

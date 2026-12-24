package com.sidescreen.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WirelessReconnectTest {
    private val stable = ReconnectPolicy.STABLE_SESSION_MS

    @Test
    fun retriesBackOffThenStopWhenTheWindowEnds() {
        val policy = ReconnectPolicy()
        policy.sessionStarted(0)
        assertTrue(policy.shouldReconnect(StreamEnd.LINK_LOST, 100_000))
        assertEquals(listOf(300L, 1_000L, 2_000L, 3_000L, 5_000L, 5_000L), List(6) { policy.nextDelayMs(100_000) })
        assertNull(policy.nextDelayMs(100_000 + ReconnectPolicy.WINDOW_MS))
    }

    @Test
    fun hostRestartReconnects() {
        val policy = ReconnectPolicy()
        policy.sessionStarted(0)
        // Even a short first session: nobody has reconnected automatically yet.
        assertTrue(policy.shouldReconnect(StreamEnd.HOST_CLOSED, 1_000))
    }

    @Test
    fun evictedAutomaticSessionBacksOffInsteadOfFightingAnotherDevice() {
        val policy = ReconnectPolicy()
        policy.sessionStarted(0)
        assertTrue(policy.shouldReconnect(StreamEnd.HOST_CLOSED, 60_000))
        policy.nextDelayMs(60_000)
        policy.sessionStarted(60_500)
        assertFalse(policy.shouldReconnect(StreamEnd.HOST_CLOSED, 61_000))
    }

    @Test
    fun flappingLinkSharesOneWindowAndAStableSessionRenewsIt() {
        val policy = ReconnectPolicy()
        policy.sessionStarted(0)
        assertTrue(policy.shouldReconnect(StreamEnd.LINK_LOST, 20_000))
        policy.nextDelayMs(20_000)
        policy.sessionStarted(21_000)
        assertTrue(policy.shouldReconnect(StreamEnd.LINK_LOST, 22_000))
        assertNull(policy.nextDelayMs(20_000 + ReconnectPolicy.WINDOW_MS))

        policy.sessionStarted(90_000)
        assertTrue(policy.shouldReconnect(StreamEnd.HOST_CLOSED, 90_000 + stable))
        assertEquals(300L, policy.nextDelayMs(90_000 + stable))
    }

    @Test
    fun backgroundTimeDoesNotUseUpTheWindow() {
        val policy = ReconnectPolicy()
        policy.nextDelayMs(0)
        policy.restartWindow(500_000)
        assertNotNull(policy.nextDelayMs(500_000))
    }

    @Test
    fun silenceIsOnlyFatalAfterTheMacWasHeardAndForEnoughTicks() {
        val detector = SilenceDetector(limitTicks = 3)
        repeat(10) { assertFalse(detector.tick()) }
        detector.heard()
        assertFalse(detector.tick())
        assertFalse(detector.tick())
        assertFalse(detector.tick())
        detector.heard()
        assertFalse(detector.tick())
        assertFalse(detector.tick())
        assertFalse(detector.tick())
        assertTrue(detector.tick())
    }

    @Test
    fun savedAddressFailureWaitsForTheLookup() {
        val moved = EndpointRace<String>("10.0.0.2")
        assertEquals(EndpointRace.Step.Wait, moved.savedFailed("unreachable"))
        assertEquals(EndpointRace.Step.Connect("10.0.0.9"), moved.lookupFinished("10.0.0.9"))

        val gone = EndpointRace<String>("10.0.0.2")
        gone.savedFailed("unreachable")
        assertEquals(EndpointRace.Step.Fail("unreachable"), gone.lookupFinished(null))

        val same = EndpointRace<String>("10.0.0.2")
        assertEquals(EndpointRace.Step.Wait, same.lookupFinished("10.0.0.2"))
        assertEquals(EndpointRace.Step.Fail("unreachable"), same.savedFailed("unreachable"))
    }

    @Test
    fun lookupReplacesASavedAttemptThatIsStillHanging() {
        val race = EndpointRace<String>("10.0.0.2")
        assertEquals(EndpointRace.Step.Connect("10.0.0.9"), race.lookupFinished("10.0.0.9"))
    }
}

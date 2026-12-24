package com.sidescreen.app
import org.junit.Assert.assertEquals
import org.junit.Test
class ReceiverFeedbackTest {
    @Test fun reportsNetworkDelaySeparateFromDecodeAndResetsWindow() {
        val stats = ReceiverFeedback()
        stats.packet(); stats.packet(); stats.loss(3)
        stats.assembled(9, 12.0); stats.assembled(10, 4.0)
        val report = stats.snapshot(1_000_000_000)
        assertEquals(2, report["packets"])
        assertEquals(3, report["missingFragments"])
        assertEquals(8.0, report["assemblyMs"])
        assertEquals(12.0, report["assemblyMaxMs"])
        assertEquals(10L, report["lastReceivedFrameID"])
        assertEquals(0, stats.snapshot(2_000_000_000)["lossEvents"])
    }
    @Test fun reportsStageAveragesAndLossReasonsThenResets() {
        val stats = ReceiverFeedback()
        assertEquals(null, stats.snapshot(1)["stageCount"])
        stats.stages(ReceiverStages(1.0, 4.0, 0.5, 20.0))
        stats.stages(ReceiverStages(3.0, 6.0, 0.5, 30.0))
        stats.lossKind(UdpLossKind.GAP_WAITED); stats.lossKind(UdpLossKind.GAP_WAITED)
        stats.lossKind(UdpLossKind.DEADLINE); stats.lateFragment()
        stats.ping(7.5)
        val report = stats.snapshot(2)
        assertEquals(2, report["stageCount"])
        assertEquals(32.5, report["stageTotalMs"])
        assertEquals(39.5, report["stageTotalMaxMs"])
        assertEquals(2.0, report["stageMainQueueMs"])
        assertEquals(5.0, report["stageDecodeMs"])
        assertEquals(25.0, report["stagePresentMs"])
        assertEquals(2, report["lossGapWaited"])
        assertEquals(1, report["lossDeadline"])
        assertEquals(1, report["lateFragments"])
        assertEquals(7.5, report["pingMs"])
        val next = stats.snapshot(3)
        assertEquals(null, next["stageCount"])
        assertEquals(0, next["lossGapWaited"])
        assertEquals(0, next["lateFragments"])
    }
    @Test fun presentationRateDoesNotRemainStaleAfterPause() {
        val stats = ReceiverFeedback()
        stats.presentation(60.0, 1.5, 1_000_000_000)
        assertEquals(60.0, stats.snapshot(1_100_000_000)["presentationFps"])
        assertEquals(0.0, stats.snapshot(4_000_000_000)["presentationFps"])
    }
}

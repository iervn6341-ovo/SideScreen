package com.sidescreen.app

/** Where one decoded access unit spent its time on this device, in milliseconds. */
internal data class ReceiverStages(
    val inputWaitMs: Double,
    val decodeMs: Double,
    val releaseMs: Double,
    val presentMs: Double,
) {
    val totalMs: Double get() = inputWaitMs + decodeMs + releaseMs + presentMs
}

/** One-second, local-clock transport windows. Safe across UDP/codec/control workers. */
internal class ReceiverFeedback {
    private var packets = 0
    private var missing = 0
    private var losses = 0
    private var frames = 0
    private var assemblySum = 0.0
    private var assemblyMax = 0.0
    private var lastFrame = 0L
    private var presentationFps = 0.0
    private var presentationJitter = 0.0
    private var presentationAt = 0L
    private var stageCount = 0
    private var stageSum = ReceiverStages(0.0, 0.0, 0.0, 0.0)
    private var stageTotalMax = 0.0
    private var pingMs: Double? = null
    private val lossKinds = IntArray(UdpLossKind.values().size)
    private var lateFragments = 0

    @Synchronized fun packet() { packets++ }
    @Synchronized fun loss(missingFragments: Int) { losses++; missing += missingFragments.coerceAtLeast(0) }
    @Synchronized fun lossKind(kind: UdpLossKind) { lossKinds[kind.ordinal]++ }
    @Synchronized fun lateFragment() { lateFragments++ }
    @Synchronized fun assembled(frameId: Long, ageMs: Double) {
        frames++; assemblySum += ageMs; assemblyMax = maxOf(assemblyMax, ageMs); lastFrame = frameId
    }
    @Synchronized fun presentation(fps: Double, jitterMs: Double, nowNs: Long) {
        presentationFps = fps; presentationJitter = jitterMs; presentationAt = nowNs
    }
    @Synchronized fun stages(stages: ReceiverStages) {
        stageCount++
        stageSum = ReceiverStages(
            stageSum.inputWaitMs + stages.inputWaitMs, stageSum.decodeMs + stages.decodeMs,
            stageSum.releaseMs + stages.releaseMs, stageSum.presentMs + stages.presentMs,
        )
        stageTotalMax = maxOf(stageTotalMax, stages.totalMs)
    }
    @Synchronized fun ping(ms: Double) { pingMs = ms }
    @Synchronized fun snapshot(nowNs: Long): Map<String, Any> {
        val active = nowNs - presentationAt < 2_000_000_000L
        val result = buildMap<String, Any> {
            put("packets", packets); put("missingFragments", missing); put("lossEvents", losses)
            put("assemblyMs", if (frames > 0) assemblySum / frames else 0.0)
            put("assemblyMaxMs", assemblyMax); put("lastReceivedFrameID", lastFrame)
            put("presentationFps", if (active) presentationFps else 0.0)
            put("presentationJitterMs", if (active) presentationJitter else 0.0)
            put("presentationStage", "surfaceRelease")
            put("lossGapWaited", lossKinds[UdpLossKind.GAP_WAITED.ordinal])
            put("lossGapSkipped", lossKinds[UdpLossKind.GAP_SKIPPED.ordinal])
            put("lossDeadline", lossKinds[UdpLossKind.DEADLINE.ordinal])
            put("lossOther", lossKinds[UdpLossKind.OTHER.ordinal])
            put("lateFragments", lateFragments)
            pingMs?.let { put("pingMs", it) }
            if (stageCount > 0) {
                // The Mac's stage names come from the iPad's renderer. Here:
                // mainQueue = waiting for a codec input buffer, render = output
                // callback to release, and the iPad-only stages are zero.
                put("stageCount", stageCount)
                put("stageTotalMs", (stageSum.totalMs) / stageCount)
                put("stageTotalMaxMs", stageTotalMax)
                put("stageDecodeMs", stageSum.decodeMs / stageCount)
                put("stageMainQueueMs", stageSum.inputWaitMs / stageCount)
                put("stageDrawWaitMs", 0.0)
                put("stageDrawableMs", 0.0)
                put("stageRenderMs", stageSum.releaseMs / stageCount)
                put("stagePresentMs", stageSum.presentMs / stageCount)
            }
        }
        packets = 0; missing = 0; losses = 0; frames = 0; assemblySum = 0.0; assemblyMax = 0.0
        stageCount = 0; stageSum = ReceiverStages(0.0, 0.0, 0.0, 0.0); stageTotalMax = 0.0
        lossKinds.fill(0); lateFragments = 0
        return result
    }
}

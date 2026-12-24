package com.sidescreen.app

import java.util.TreeMap

internal data class ReassembledUdpFrame(
    val buffer: ByteArray,
    val size: Int,
    val frameId: Long,
    val isKeyframe: Boolean,
)

/**
 * Reassembles a very small ordered window of fragmented UDP video frames.
 *
 * Wi-Fi may deliver the first packet of frame N+1 before the final packet of
 * frame N. Treating that as immediate loss needlessly breaks the inter-frame
 * reference chain and forces a large IDR. This window tolerates one-frame
 * reordering while bounding added latency and memory.
 */
internal enum class UdpLossKind {
    /** The next frame had started and the incomplete one outlasted the reorder grace. */
    GAP_WAITED,

    /** Two newer frames had started, whatever the incomplete one's age. */
    GAP_SKIPPED,

    /** The incomplete frame reached the hard assembly deadline. */
    DEADLINE,
    OTHER,
}

internal class UdpFrameReassembler(
    private val acquireBuffer: (Int) -> ByteArray,
    private val releaseBuffer: (ByteArray) -> Unit,
    private val onFrame: (ReassembledUdpFrame) -> Unit,
    private val onLoss: (String) -> Unit,
    private val payloadSize: Int = 1200,
    private val maxFrameSize: Int = 16 * 1024 * 1024,
    private val maxInProgressFrames: Int = 8,
    private val reorderGraceNs: Long = 12_000_000L,
    private val onPacket: () -> Unit = {},
    private val onAssembly: (Long, Double) -> Unit = { _, _ -> },
    private val onLossReport: (Int) -> Unit = {},
    private val onLossKind: (UdpLossKind) -> Unit = {},
    private val onLateFragment: () -> Unit = {},
) {
    private data class Assembly(
        val frameId: Long,
        val fragmentCount: Int,
        val isKeyframe: Boolean,
        val buffer: ByteArray,
        val seen: BooleanArray,
        val firstPacketNs: Long,
        var fragmentsReceived: Int = 0,
        var frameSize: Int = 0,
    ) {
        val isComplete: Boolean
            get() = fragmentsReceived == fragmentCount && frameSize > 0
    }

    private val frames = TreeMap<Long, Assembly>()
    private val maxFragments = (maxFrameSize + payloadSize - 1) / payloadSize
    private var lastDeliveredFrameId = 0L
    private var waitingForKeyframe = false
    private var lastKeyframeAskNs = 0L

    // Newest frame given up on: its later fragments mean the wait was too short.
    private var abandonedThroughFrameId = 0L

    /**
     * How long an incomplete frame may wait. Wi-Fi delivered every fragment
     * declared missing, only up to ~100 ms late (2026-11-02: 36 deadlines, 881
     * late fragments, 0 lost), and each give-up cost a strip IDR and a visible
     * hitch. A late fragment stretches the wait to cover what was seen; a calm
     * link brings it back down.
     */
    private var deadlineNs = BASE_DEADLINE_NS
    private var lastLateNs = 0L
    private val abandonedStarts = LinkedHashMap<Long, Long>() // frame id → first packet

    val deadlineMs: Long get() = deadlineNs / 1_000_000L

    fun acceptPacket(
        packet: ByteArray,
        length: Int,
        nowNs: Long,
    ) {
        if (length < HEADER_SIZE || length > packet.size) return

        val frameId = readUInt32(packet, 0)
        val fragmentIndex = readUInt16(packet, 4)
        val fragmentCount = readUInt16(packet, 6)
        val isKeyframe = packet[8].toInt() and KEYFRAME_FLAG != 0
        val payloadLength = length - HEADER_SIZE

        if (fragmentCount !in 1..maxFragments || fragmentIndex >= fragmentCount) return
        if (payloadLength <= 0 || payloadLength > payloadSize) return
        onPacket()
        if (frameId <= lastDeliveredFrameId) return
        if (frameId <= abandonedThroughFrameId) {
            onLateFragment()
            abandonedStarts[frameId]?.let { start ->
                deadlineNs = (nowNs - start + DEADLINE_MARGIN_NS).coerceIn(deadlineNs, MAX_DEADLINE_NS)
            }
            lastLateNs = nowNs
        }
        // P-frames after an IDR still being assembled are kept: dropping them
        // broke the chain again right after the IDR recovered it.
        if (waitingForKeyframe && !isKeyframe && frames.none { (id, a) -> a.isKeyframe && id < frameId }) {
            // The IDR asked for may have been lost whole, or its request
            // dropped: nothing else would ever ask again, and this stream
            // (one strip, in tile mode) would stay frozen while others move.
            if (frames.values.none { it.isKeyframe } && nowNs - lastKeyframeAskNs >= KEYFRAME_WAIT_RETRY_NS) {
                lastKeyframeAskNs = nowNs
                onLoss("still waiting for keyframe at frame $frameId")
            }
            return
        }

        var assembly = frames[frameId]
        if (assembly == null) {
            if (frames.size >= maxInProgressFrames) {
                declareLoss(nowNs, "UDP reassembly window exhausted at frame $frameId")
                if (!isKeyframe) return
            }

            assembly =
                Assembly(
                    frameId = frameId,
                    fragmentCount = fragmentCount,
                    isKeyframe = isKeyframe,
                    buffer = acquireBuffer(fragmentCount * payloadSize),
                    seen = BooleanArray(fragmentCount),
                    firstPacketNs = nowNs,
                )
            frames[frameId] = assembly
        } else if (
            assembly.fragmentCount != fragmentCount ||
            assembly.isKeyframe != isKeyframe
        ) {
            declareLoss(nowNs, "inconsistent UDP metadata for frame $frameId")
            return
        }

        if (assembly.seen[fragmentIndex]) return

        val offset = fragmentIndex * payloadSize
        if (offset + payloadLength > assembly.buffer.size) {
            declareLoss(nowNs, "invalid UDP payload bounds for frame $frameId")
            return
        }

        System.arraycopy(packet, HEADER_SIZE, assembly.buffer, offset, payloadLength)
        assembly.seen[fragmentIndex] = true
        assembly.fragmentsReceived++
        if (fragmentIndex == fragmentCount - 1) {
            assembly.frameSize = offset + payloadLength
        }

        drainCompletedFrames(nowNs)
    }

    /** Only incomplete assemblies get a deadline. Blocking receive wakes as
     * soon as new data arrives, even when the idle timeout is long. */
    fun receiveTimeoutMs(nowNs: Long): Int {
        val oldest = frames.values.minOfOrNull { it.firstPacketNs } ?: return 2000
        return ((oldest + deadlineNs - nowNs + 999_999L) / 1_000_000L).coerceIn(1, 2000).toInt()
    }

    fun expire(nowNs: Long) {
        if (lastLateNs != 0L && nowNs - lastLateNs >= CALM_RESET_NS) {
            deadlineNs = BASE_DEADLINE_NS
            lastLateNs = 0L
        }
        if (frames.values.any { nowNs - it.firstPacketNs >= deadlineNs }) {
            declareLoss(nowNs, "UDP incomplete frame deadline", UdpLossKind.DEADLINE)
        }
    }

    fun close() {
        releaseAllAssemblies()
    }

    private fun drainCompletedFrames(nowNs: Long) {
        while (frames.isNotEmpty()) {
            if (waitingForKeyframe) {
                val keyframe = frames.values.firstOrNull { it.isKeyframe && it.isComplete } ?: return
                releaseAssembliesBefore(keyframe.frameId)
                frames.remove(keyframe.frameId)
                deliver(keyframe, nowNs)
                waitingForKeyframe = false
                continue
            }

            val expectedFrameId =
                if (lastDeliveredFrameId == 0L) {
                    frames.firstKey()
                } else {
                    lastDeliveredFrameId + 1L
                }
            val expected = frames[expectedFrameId]

            if (expected?.isComplete == true) {
                frames.remove(expectedFrameId)
                deliver(expected, nowNs)
                continue
            }

            val completeKeyframe = frames.values.firstOrNull { it.isKeyframe && it.isComplete }
            if (completeKeyframe != null) {
                releaseAssembliesBefore(completeKeyframe.frameId)
                frames.remove(completeKeyframe.frameId)
                deliver(completeKeyframe, nowNs)
                waitingForKeyframe = false
                continue
            }

            val newestFrameId = frames.lastKey()
            val oldestRelevant = expected ?: frames.firstEntry()?.value ?: return
            val waitedTooLong =
                newestFrameId > expectedFrameId &&
                    nowNs - oldestRelevant.firstPacketNs >= reorderGraceNs
            val skippedTwoFrames = newestFrameId >= expectedFrameId + 2L

            if (waitedTooLong || skippedTwoFrames) {
                declareLoss(
                    nowNs,
                    "UDP frame gap: expected=$expectedFrameId newest=$newestFrameId",
                    if (skippedTwoFrames) UdpLossKind.GAP_SKIPPED else UdpLossKind.GAP_WAITED,
                )
            }
            return
        }
    }

    private fun deliver(assembly: Assembly, nowNs: Long) {
        onAssembly(assembly.frameId, (nowNs - assembly.firstPacketNs) / 1_000_000.0)
        lastDeliveredFrameId = assembly.frameId
        onFrame(
            ReassembledUdpFrame(
                buffer = assembly.buffer,
                size = assembly.frameSize,
                frameId = assembly.frameId,
                isKeyframe = assembly.isKeyframe,
            ),
        )
    }

    private fun declareLoss(nowNs: Long, reason: String, kind: UdpLossKind = UdpLossKind.OTHER) {
        lastKeyframeAskNs = nowNs
        onLossReport(frames.values.sumOf { it.fragmentCount - it.fragmentsReceived })
        onLossKind(kind)
        for (assembly in frames.values) {
            abandonedStarts[assembly.frameId] = assembly.firstPacketNs
            if (abandonedStarts.size > 32) abandonedStarts.remove(abandonedStarts.keys.first())
        }
        if (frames.isNotEmpty()) abandonedThroughFrameId = maxOf(abandonedThroughFrameId, frames.lastKey())
        releaseAllAssemblies()
        waitingForKeyframe = true
        onLoss(reason)
    }

    private fun releaseAssembliesBefore(frameId: Long) {
        val iterator = frames.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next()
            if (entry.key >= frameId) break
            releaseBuffer(entry.value.buffer)
            iterator.remove()
        }
    }

    private fun releaseAllAssemblies() {
        frames.values.forEach { releaseBuffer(it.buffer) }
        frames.clear()
    }

    private fun readUInt16(
        bytes: ByteArray,
        offset: Int,
    ): Int =
        ((bytes[offset].toInt() and 0xFF) shl 8) or
            (bytes[offset + 1].toInt() and 0xFF)

    private fun readUInt32(
        bytes: ByteArray,
        offset: Int,
    ): Long =
        ((bytes[offset].toLong() and 0xFF) shl 24) or
            ((bytes[offset + 1].toLong() and 0xFF) shl 16) or
            ((bytes[offset + 2].toLong() and 0xFF) shl 8) or
            (bytes[offset + 3].toLong() and 0xFF)

    private companion object {
        private const val BASE_DEADLINE_NS = 50_000_000L
        private const val MAX_DEADLINE_NS = 160_000_000L
        private const val DEADLINE_MARGIN_NS = 15_000_000L
        private const val CALM_RESET_NS = 10_000_000_000L
        private const val KEYFRAME_WAIT_RETRY_NS = 1_000_000_000L

        const val HEADER_SIZE = 10
        const val KEYFRAME_FLAG = 1
    }
}

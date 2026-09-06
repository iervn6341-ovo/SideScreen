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
internal class UdpFrameReassembler(
    private val acquireBuffer: (Int) -> ByteArray,
    private val releaseBuffer: (ByteArray) -> Unit,
    private val onFrame: (ReassembledUdpFrame) -> Unit,
    private val onLoss: (String) -> Unit,
    private val payloadSize: Int = 1200,
    private val maxFrameSize: Int = 16 * 1024 * 1024,
    private val maxInProgressFrames: Int = 3,
    private val reorderGraceNs: Long = 12_000_000L,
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
        if (frameId <= lastDeliveredFrameId) return
        if (waitingForKeyframe && !isKeyframe) return

        var assembly = frames[frameId]
        if (assembly == null) {
            if (frames.size >= maxInProgressFrames) {
                declareLoss("UDP reassembly window exhausted at frame $frameId")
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
            declareLoss("inconsistent UDP metadata for frame $frameId")
            return
        }

        if (assembly.seen[fragmentIndex]) return

        val offset = fragmentIndex * payloadSize
        if (offset + payloadLength > assembly.buffer.size) {
            declareLoss("invalid UDP payload bounds for frame $frameId")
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

    fun close() {
        releaseAllAssemblies()
    }

    private fun drainCompletedFrames(nowNs: Long) {
        while (frames.isNotEmpty()) {
            if (waitingForKeyframe) {
                val keyframe = frames.values.firstOrNull { it.isKeyframe && it.isComplete } ?: return
                releaseAssembliesBefore(keyframe.frameId)
                frames.remove(keyframe.frameId)
                deliver(keyframe)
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
                deliver(expected)
                continue
            }

            val completeKeyframe = frames.values.firstOrNull { it.isKeyframe && it.isComplete }
            if (completeKeyframe != null) {
                releaseAssembliesBefore(completeKeyframe.frameId)
                frames.remove(completeKeyframe.frameId)
                deliver(completeKeyframe)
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
                    "UDP frame gap: expected=$expectedFrameId newest=$newestFrameId",
                )
            }
            return
        }
    }

    private fun deliver(assembly: Assembly) {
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

    private fun declareLoss(reason: String) {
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
        const val HEADER_SIZE = 10
        const val KEYFRAME_FLAG = 1
    }
}

package com.sidescreen.app

import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaCodecInfo
import android.os.Build

/**
 * One-shot decoder capability probe. AVC-only devices (e.g. Onyx Boox
 * Nova Air C, whose vendor media_codecs.xml disables HEVC) drive the
 * H.264 wire-protocol negotiation.
 */
object CodecCapabilities {
    @Volatile var main10Failed = false
    val hasMain10Hardware: Boolean by lazy { main10HardwareDecoder(320, 240, 30.0) != null }

    // Fail closed for Main10: software decode would violate the latency budget.
    fun main10HardwareDecoder(width: Int, height: Int, fps: Double): String? = try {
        MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.firstOrNull { info ->
            if (!isUsableHardwareDecoder(info, MediaFormat.MIMETYPE_VIDEO_HEVC)) return@firstOrNull false
            val hardware = if (Build.VERSION.SDK_INT >= 29) info.isHardwareAccelerated
                else !info.name.startsWith("OMX.google.") && !info.name.startsWith("c2.android.")
            if (!hardware) return@firstOrNull false
            val caps = runCatching { info.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_HEVC) }.getOrNull()
                ?: return@firstOrNull false
            caps.profileLevels.any { it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10 } &&
                caps.videoCapabilities?.areSizeAndRateSupported(width, height, fps) == true
        }?.name
    } catch (_: Exception) { null }

    fun isUsableHardwareDecoder(info: MediaCodecInfo, mime: String): Boolean {
        val name = info.name.lowercase()
        if (info.isEncoder || name.endsWith(".secure") ||
            info.supportedTypes.none { it.equals(mime, true) }) return false
        if (Build.VERSION.SDK_INT >= 29 && !info.isHardwareAccelerated) return false
        if (name.startsWith("omx.google.") || name.startsWith("c2.android.")) return false
        return mime != MediaFormat.MIMETYPE_VIDEO_HEVC ||
            !(name.startsWith("omx.sprd.") || name.startsWith("c2.sprd."))
    }

    private val hardwareCodecs by lazy {
        runCatching { MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.toList() }.getOrDefault(emptyList())
    }
    val hasHevcDecoder: Boolean by lazy {
        hardwareCodecs.any { isUsableHardwareDecoder(it, MediaFormat.MIMETYPE_VIDEO_HEVC) }
    }

    // Declared capability, NOT a sustained-throughput benchmark. Probe all
    // usable decoders rather than choosing one by its nominal maximum area.
    fun maxStreamSize(mime: String, width: Int, height: Int, fps: Int): Pair<Int, Int>? {
        if (width <= 0 || height <= 0) return null
        return hardwareCodecs.filter { isUsableHardwareDecoder(it, mime) }.mapNotNull { info ->
            val caps = runCatching { info.getCapabilitiesForType(mime).videoCapabilities }.getOrNull()
                ?: return@mapNotNull null
            for (step in 0..60) {
                val scale = Math.pow(0.95, step.toDouble())
                val w = ((width * scale).toInt() / caps.widthAlignment) * caps.widthAlignment
                val h = ((height * scale).toInt() / caps.heightAlignment) * caps.heightAlignment
                if (w < 320 || h < 320) break
                if (runCatching { caps.areSizeAndRateSupported(w, h, fps.coerceAtLeast(1).toDouble()) }.getOrDefault(false))
                    return@mapNotNull w to h
            }
            null
        }.maxByOrNull { it.first.toLong() * it.second }
    }

    fun preferredStreamMime(width: Int, height: Int): String {
        if (!hasHevcDecoder) return MediaFormat.MIMETYPE_VIDEO_AVC
        val hevc = maxStreamSize(MediaFormat.MIMETYPE_VIDEO_HEVC, width, height, 60)
        val avc = maxStreamSize(MediaFormat.MIMETYPE_VIDEO_AVC, width, height, 60)
        if (avc != null && (hevc == null ||
            avc.first.toDouble() * avc.second >= hevc.first.toDouble() * hevc.second * 1.2))
            return MediaFormat.MIMETYPE_VIDEO_AVC
        return MediaFormat.MIMETYPE_VIDEO_HEVC
    }
}

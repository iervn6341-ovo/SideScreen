package com.sidescreen.app

/**
 * Strip layout of a tile-mode stream (Mac "tileLayout" extension message).
 * Each strip is an independent HEVC stream of [width] x strip height.
 */
internal data class TileGeometry(
    val width: Int,
    val height: Int,
    val strips: List<Strip>,
) {
    data class Strip(val y: Int, val height: Int)

    /**
     * Whole-pixel top/bottom of each strip inside a view [viewHeight] tall.
     * Computed from the strip edges, so neighbours share an edge exactly and
     * no gap or overlap appears at any scale.
     */
    fun viewBounds(viewHeight: Int): List<IntRange> =
        strips.map { strip ->
            val top = Math.round(strip.y.toDouble() * viewHeight / height).toInt()
            val bottom = Math.round((strip.y + strip.height).toDouble() * viewHeight / height).toInt()
            top until bottom
        }

    companion object {
        const val SUPPORTED_TILES = 4

        /** Validates the host's layout; null for anything inconsistent. */
        fun of(
            width: Int,
            height: Int,
            strips: List<Pair<Int, Int>>,
        ): TileGeometry? {
            if (width <= 0 || height <= 0 || strips.size !in 1..SUPPORTED_TILES) return null
            var expectedY = 0
            for ((y, h) in strips) {
                if (y != expectedY || h <= 0) return null
                expectedY += h
            }
            if (expectedY != height) return null
            return TileGeometry(width, height, strips.map { Strip(it.first, it.second) })
        }
    }
}

/** The strips of one captured frame, sent before each strip's data after "tileSync". */
internal data class TileFrameGroup(val id: Long, val strips: Int) {
    companion object {
        const val PREFIX_SIZE = 5

        /** Reads the prefix and moves the access unit to the start of [buffer]. */
        fun strip(buffer: ByteArray, size: Int): TileFrameGroup? {
            if (size <= PREFIX_SIZE || size > buffer.size) return null
            var id = 0L
            for (i in 0 until 4) id = (id shl 8) or (buffer[i].toLong() and 0xff)
            val strips = buffer[4].toInt() and 0xff
            System.arraycopy(buffer, PREFIX_SIZE, buffer, 0, size - PREFIX_SIZE)
            return TileFrameGroup(id, strips)
        }
    }
}

/** Header of one strip sent over TCP (USB tile mode): tile, flags, big-endian size. */
internal data class TileTcpFrameHeader(val tile: Int, val isKeyframe: Boolean, val size: Int) {
    companion object {
        fun read(input: java.io.DataInput, maxSize: Int): TileTcpFrameHeader {
            val tile = input.readUnsignedByte()
            val flags = input.readUnsignedByte()
            val size = input.readInt()
            if (size <= 0 || size > maxSize) throw java.io.IOException("Invalid strip size: $size")
            return TileTcpFrameHeader(tile, flags and 1 != 0, size)
        }
    }
}

/**
 * Releases the strips of one captured frame to their surfaces together, so a
 * moving image never spans two frames at a seam. A late or lost strip holds its
 * frame for at most [timeoutMs]. The releases run under this object's lock, in
 * strip order, with one shared timestamp.
 *
 * [timeoutMs] follows the network: a fixed 33 ms showed about 10% of frames
 * with a strip missing over Wi-Fi while the assembly wait had grown to 114 ms
 * (2026-11-02), and the user saw tearing.
 */
internal class TileFrameGate(
    private val schedule: (delayMs: Long, block: () -> Unit) -> Unit,
    private val timeoutMs: () -> Long = { 33L },
    private val now: () -> Long = System::nanoTime,
    private val pacer: FramePacer? = null,
) {
    private class OpenGroup(val expected: Int) {
        var arrived = 0
        val releases = java.util.TreeMap<Int, (Long) -> Unit>()
    }

    private val open = java.util.TreeMap<Long, OpenGroup>()
    private var committed = 0L
    private var broken = 0
    private var complete = 0
    private var partial = 0
    private var closed = false

    /** Discard held buffers and make already scheduled timeouts harmless. */
    @Synchronized
    fun close() {
        closed = true
        open.clear()
    }

    @Synchronized
    fun arrived(
        tile: Int,
        group: TileFrameGroup,
        release: (timestampNs: Long) -> Unit,
    ) {
        if (closed) return
        val bit = 1 shl tile
        broken = broken and bit.inv()
        if (group.id <= committed) {
            // Its frame went without it; it is still the strip's newest image.
            partial++
            release(now())
            return
        }
        val entry = open[group.id]
        val current = entry ?: OpenGroup(group.strips).also { open[group.id] = it }
        current.arrived = current.arrived or bit
        current.releases[tile] = release
        commitReady()
        if (entry == null) schedule(timeoutMs()) { expire(group.id) }
    }

    /** The strip sends nothing until its IDR: frames stop waiting for it. */
    @Synchronized
    fun stripBroke(tile: Int) {
        if (closed) return
        broken = broken or (1 shl tile)
        commitReady()
    }

    @Synchronized
    fun takeCounts(): Pair<Int, Int> = (complete to partial).also { complete = 0; partial = 0 }

    @Synchronized
    private fun expire(id: Long) {
        if (closed) return
        if (id > committed) commit(id)
    }

    private fun commitReady() {
        val ready = open.descendingMap().entries.firstOrNull { (_, group) ->
            group.expected and broken.inv() and group.arrived.inv() == 0
        } ?: return
        commit(ready.key)
    }

    /** `id` and any older frame, oldest first, as one update. */
    private fun commit(id: Long) {
        val timestamp = now().let { pacer?.presentAt(it) ?: it }
        val due = open.headMap(id, true)
        for (group in due.values) {
            if (group.arrived == group.expected) complete++ else partial++
            group.releases.values.forEach { it(timestamp) }
        }
        due.clear()
        committed = id
    }
}

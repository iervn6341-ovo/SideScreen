package com.sidescreen.app

/** Full window pixels are independent of the last stream's aspect-ratio layout. */
object RendererSizePolicy {
    fun resolve(windowWidth: Int, windowHeight: Int, fallbackWidth: Int, fallbackHeight: Int): Pair<Int, Int> {
        val width = if (windowWidth > 0 && windowHeight > 0) windowWidth else fallbackWidth
        val height = if (windowWidth > 0 && windowHeight > 0) windowHeight else fallbackHeight
        return width.coerceIn(320, 16384) to height.coerceIn(320, 16384)
    }
}

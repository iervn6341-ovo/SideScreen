package com.sidescreen.app

import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.cardview.widget.CardView
import androidx.core.widget.NestedScrollView

/** Preserve view bindings while giving the device list its own scroll column. */
internal class PairingPanelLayout(
    private val card: CardView,
    private val wirelessContent: LinearLayout,
    private val nearby: View,
    wireless: Boolean,
) {
    private val density = card.resources.displayMetrics.density
    private val mainScroll = card.getChildAt(0) as NestedScrollView
    private val content = mainScroll.getChildAt(0) as LinearLayout
    private val originalIndex = wirelessContent.indexOfChild(nearby)
    private val columns = LinearLayout(card.context).apply { orientation = LinearLayout.HORIZONTAL }
    private val nearbyScroll = NestedScrollView(card.context)
    private var enabled = wireless
    private var wide = false

    init {
        card.removeView(mainScroll)
        columns.addView(mainScroll, LinearLayout.LayoutParams(0, -1, 1f))
        columns.addView(nearbyScroll, LinearLayout.LayoutParams(0, -1, 1f))
        card.addView(columns, FrameLayout.LayoutParams(-1, -1))
        nearbyScroll.visibility = View.GONE
        card.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> update() }
        update()
    }
    fun setWireless(value: Boolean) { enabled = value; update() }
    private fun update() {
        val next = enabled && card.width / density >= 660 && card.resources.configuration.fontScale < 1.5f
        if (next == wide) return
        wide = next
        (nearby.parent as? android.view.ViewGroup)?.removeView(nearby)
        if (wide) {
            nearbyScroll.addView(nearby, FrameLayout.LayoutParams(-1, -2))
            nearbyScroll.setPadding(0, (24 * density).toInt(), (24 * density).toInt(), (24 * density).toInt())
            nearbyScroll.visibility = View.VISIBLE
        } else {
            nearbyScroll.visibility = View.GONE
            wirelessContent.addView(nearby, originalIndex, LinearLayout.LayoutParams(-1, -2))
        }
        val padding = ((if (wide) 24 else 40) * density).toInt()
        content.setPadding(padding, padding, padding, padding)
        val icon = content.getChildAt(0)
        icon.layoutParams = icon.layoutParams.apply {
            width = ((if (wide) 48 else 80) * density).toInt()
            height = width
        }
        val inset = ((if (wide) 8 else 14) * density).toInt()
        icon.setPadding(inset, inset, inset, inset)
    }
}

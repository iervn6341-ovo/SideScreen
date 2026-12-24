package com.sidescreen.app
import org.junit.Assert.assertEquals
import org.junit.Test

class RendererSizePolicyTest {
    @Test fun fullWindowSurvivesPreviousFourThreeStream() {
        assertEquals(2800 to 1752, RendererSizePolicy.resolve(2800, 1752, 2336, 1752))
    }
    @Test fun splitWindowIsNotReplacedByPhysicalPanel() {
        assertEquals(1400 to 1752, RendererSizePolicy.resolve(1400, 1752, 2800, 1752))
    }
    @Test fun unlaidOutWindowUsesDisplayAndKeepsOrientation() {
        assertEquals(1752 to 2800, RendererSizePolicy.resolve(0, 0, 1752, 2800))
    }
}

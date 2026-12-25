package com.droiddock.app.ui.components

import androidx.compose.foundation.lazy.LazyItemScope
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import com.droiddock.app.ui.theme.DockTheme

/**
 * Hands a new screen's list its rows over a few frames instead of all in the first one. Composing a screenful of cards
 * takes several frames' worth of time, and it happens at the moment a tab is tapped: that one long frame is the stutter
 * at the start of a page change. The page is still sliding in when its last row arrives.
 */
@Stable
internal class ListStage(all: Boolean) {
    var shown by mutableIntStateOf(if (all) Int.MAX_VALUE else FIRST)
    /** Rows the screen asked for last time. */
    var asked = 0

    fun scope(inner: LazyListScope): LazyListScope = if (shown == Int.MAX_VALUE) inner else StagedScope(inner, this)

    companion object {
        const val FIRST = 3
        const val STEP = 2
    }
}

@Composable
internal fun rememberListStage(): ListStage {
    val animated = DockTheme.motion.enabled
    val stage = remember { ListStage(all = !animated) }
    LaunchedEffect(stage) {
        while (stage.shown < stage.asked || stage.asked == 0) {
            withFrameNanos { }
            if (stage.shown == Int.MAX_VALUE) return@LaunchedEffect
            stage.shown += ListStage.STEP
        }
        stage.shown = Int.MAX_VALUE
    }
    return stage
}

/** Passes on the first [ListStage.shown] rows and counts the rest. */
private class StagedScope(private val inner: LazyListScope, private val stage: ListStage) : LazyListScope {
    private var left = stage.shown
    init { stage.asked = 0 }

    private fun take(n: Int): Int {
        stage.asked += n
        return minOf(n, left).also { left -= it }
    }

    override fun item(key: Any?, contentType: Any?, content: @Composable LazyItemScope.() -> Unit) {
        if (take(1) > 0) inner.item(key, contentType, content)
    }

    override fun items(
        count: Int, key: ((index: Int) -> Any)?, contentType: (index: Int) -> Any?,
        itemContent: @Composable LazyItemScope.(index: Int) -> Unit,
    ) {
        val n = take(count)
        if (n > 0) inner.items(n, key, contentType, itemContent)
    }

    override fun stickyHeader(key: Any?, contentType: Any?, content: @Composable LazyItemScope.(Int) -> Unit) {
        if (take(1) > 0) inner.stickyHeader(key, contentType, content)
    }
}

package com.mystyle.purelive.astra

import android.app.ActivityManager
import android.content.Context
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.upstream.DefaultAllocator

/**
 * One allocator per decoder. The stock policy retains control of startup,
 * seeking and rebuffering. A change in wall size trims future allocation
 * without replacing the renderer, media item, or output surface.
 *
 * This deliberately does **not** implement LoadControl. Kotlin interface
 * delegation (`: LoadControl by policy`) does not forward Java interface
 * `default` methods, and media3 1.11 reworked LoadControl so the modern entry
 * points — `getBackBufferDurationUs(PlayerId)`,
 * `retainBackBufferFromKeyframe(PlayerId)`, `onPrepared(PlayerId)`, … — are
 * defaults that forward to deprecated defaults which throw
 * `IllegalStateException("… not implemented")`. A delegating wrapper inherits
 * those throwing stubs, and ExoPlayerImplInternal dies in its constructor. The
 * player is handed the inner DefaultLoadControl instead — the class media3
 * implements completely — and this wrapper only tunes the allocator ceiling.
 */
@UnstableApi
internal class PlaybackLoadControl private constructor(
    private val buffers: DefaultAllocator,
    val control: DefaultLoadControl,
    private val ceiling: Int,
    private val heapMiB: Int,
    private val wall: Boolean
) {
    @Volatile private var requested = ceiling

    fun adjust(cells: Int, bytes: Int) {
        if (wall != (cells > 0)) return
        val perPlayer = if (wall) (heapMiB / (cells.coerceIn(2, 9) * 5)).coerceIn(4, 24) else 32
        requested = minOf(ceiling, bytes.coerceIn(4 * MIB, 32 * MIB), perPlayer * MIB)
        buffers.setTargetBufferSize(requested)
    }

    companion object {
        private const val MIB = 1024 * 1024

        fun create(context: Context, cells: Int, bytes: Int): PlaybackLoadControl {
            val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            val heap = manager?.memoryClass?.takeIf { it > 0 } ?: 128
            val wall = cells > 0
            val ceilingMiB = when {
                manager?.isLowRamDevice == true -> if (wall) 6 else 12
                wall -> minOf(24, (heap / 10).coerceAtLeast(6))
                else -> minOf(32, (heap / 4).coerceAtLeast(8))
            }
            val ceiling = if (wall) ceilingMiB * MIB else bytes.coerceIn(4 * MIB, ceilingMiB * MIB)
            val allocator = DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE)
            val builder = DefaultLoadControl.Builder()
                .setAllocator(allocator)
                .setTargetBufferBytes(ceiling)
                .setPrioritizeTimeOverSizeThresholds(false)
            if (wall) builder.setBufferDurationsMs(2_000, 5_000, 500, 1_000)
            return PlaybackLoadControl(allocator, builder.build(), ceiling, heap, wall)
                .also { it.adjust(cells, bytes) }
        }
    }
}

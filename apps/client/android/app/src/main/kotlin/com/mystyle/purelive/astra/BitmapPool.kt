package com.mystyle.purelive.astra

import android.graphics.Bitmap

/**
 * Reuses pixel storage for animation frames and pre-rendered danmaku lines.
 *
 * A display list recorded for the previous frame may still reference a bitmap
 * that was just handed back, so a returned bitmap only becomes available again
 * from the following frame on. [advance] is called once per painted frame.
 *
 * Rows are rasterised on a worker while emoji rows are rasterised inline, so
 * every entry point is serialised: the critical sections are a few map lookups
 * and never hold a bitmap operation.
 */
internal class BitmapPool(private val limit: Int = 6 * 1024 * 1024) {
    private class Held(val bitmap: Bitmap, val returned: Long)

    private val buckets = HashMap<Long, ArrayDeque<Held>>()
    private var bytes = 0
    private var frame = 0L

    /** Pixel bytes currently parked for reuse. */
    val held: Int get() = bytes

    @Synchronized
    fun advance() {
        frame++
    }

    /** A matching bitmap, or null when the allocation itself fails. */
    @Synchronized
    fun obtain(width: Int, height: Int): Bitmap? {
        if (width < 1 || height < 1) return null
        val queue = buckets[key(width, height)]
        while (queue != null && queue.isNotEmpty()) {
            val held = queue.removeFirst()
            bytes -= held.bitmap.byteCount
            if (held.returned < frame && !held.bitmap.isRecycled) return held.bitmap
        }
        return try {
            Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        } catch (_: Throwable) {
            null
        }
    }

    @Synchronized
    fun release(bitmap: Bitmap) {
        if (bitmap.isRecycled) return
        val size = bitmap.byteCount
        if (size <= 0 || bytes + size > limit) return
        buckets.getOrPut(key(bitmap.width, bitmap.height)) { ArrayDeque() }
            .addLast(Held(bitmap, frame))
        bytes += size
    }

    /** Drops every idle bitmap. Live owners are untouched. */
    @Synchronized
    fun trim() {
        val entries = buckets.entries.iterator()
        while (entries.hasNext()) {
            val queue = entries.next().value
            while (queue.isNotEmpty()) bytes -= queue.removeLast().bitmap.byteCount
            entries.remove()
        }
    }

    private fun key(width: Int, height: Int) = (width.toLong() shl 32) or height.toLong()
}

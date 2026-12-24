package com.mystyle.purelive.astra

import android.app.Activity
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.PorterDuff
import android.graphics.Typeface
import android.os.Build
import android.os.SystemClock
import android.text.TextPaint
import android.util.Log
import android.view.Choreographer
import android.view.Surface
import android.view.SurfaceControl
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup

/**
 * Draws flight danmaku on its own platform layer so the Flutter surface can
 * stay still while a SurfaceView carries the video.
 *
 * Two anchoring modes:
 *
 * - SIBLING: the layer is reparented under the window and placed at z = -1, so
 *   it sits above the behind-window video SurfaceView (-2) and below the window
 *   content. The danmaku layer therefore never becomes part of the video
 *   layer's subtree, which keeps the two as separate composer planes.
 * - CHILD: fallback when the reparent is unavailable; the layer becomes a child
 *   of the video surface control and simply follows its geometry.
 *
 * The buffer only covers the danmaku band (width x height*area), never the whole
 * screen, so per-frame uploads scale with the configured area.
 */
internal object FlightSurface {
    private const val TAG = "AstraFlights"
    private const val LAYER = "astra-flight-danmaku"
    private const val MAX_ITEMS = 160

    private const val MODE_NONE = 0
    private const val MODE_SIBLING = 1
    private const val MODE_CHILD = 2

    /** Above the behind-window SurfaceView (-2), below the window buffer (0). */
    private const val SIBLING_Z = -1

    /** Flip to false to force the child anchoring everywhere. */
    private const val PREFER_SIBLING = true

    /** Grace period for the platform view to come back after a swap. */
    private const val FOLLOW_DELAY_MS = 240L

    private class Item(
        val text: String,
        val paint: TextPaint,
        val width: Float,
        val row: Int,
        val speed: Float,
        val color: Int,
        val enterAt: Long,
    ) {
        var x = 0f
    }

    private var layer: SurfaceControl? = null
    private var surface: Surface? = null
    private var anchor: SurfaceView? = null
    private var window: View? = null
    private var mode = MODE_NONE

    /** Buffer size in pixels: full width, danmaku band height. */
    private var width = 0
    private var height = 0
    private var originX = 0
    private var originY = 0

    private var fontPx = 48f
    private var speedPx = 360f
    private var alphaByte = 255
    private var borderPx = 0f
    private var area = 1f
    private var weight = 500
    private var rowLimit = 24
    private var frameGap = 16L
    private var densityScale = 1f

    private var running = false
    private var lastFrame = 0L
    private var pump: Choreographer.FrameCallback? = null
    private var lastError: String? = null
    private var rebuildPosted = false
    private val items = ArrayList<Item>(96)
    private val lanes = ArrayList<Item?>(24)
    private val location = IntArray(2)

    private val rowHeight get() = fontPx * 1.42f
    private val rowCount get() = ((height - fontPx * 0.35f) / rowHeight)
        .toInt().coerceIn(1, 24).coerceAtMost(rowLimit)

    private var followCount = 0

    private val observer = object : View.OnAttachStateChangeListener {
        override fun onViewAttachedToWindow(v: View) {}
        override fun onViewDetachedFromWindow(v: View) {
            if (anchor !== v) return
            // Swapping line, quality or output mode replaces the video
            // SurfaceView, so the layer has to latch onto the new one instead of
            // staying bound to a dead surface.
            val root = window
            release()
            if (root != null) follow(root)
        }
    }

    /** Rotation, fullscreen, split screen and picture in picture end up here. */
    private val layout = View.OnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
        syncGeometry()
    }

    /** Returns "ok-sibling", "ok-child" or the reason the layer is missing. */
    fun attach(activity: Activity, options: Any?): String {
        if (Build.VERSION.SDK_INT < 29) return "sdk-${Build.VERSION.SDK_INT}"
        val decor = activity.window?.decorView ?: return "no-window"
        val view = findSurfaceView(decor)
        if (view == null) {
            Log.w(TAG, "attach: no video SurfaceView in the window")
            return "no-view"
        }
        if (!view.isAttachedToWindow || view.width <= 0 || view.height <= 0) {
            Log.w(TAG, "attach: view not ready ${view.width}x${view.height} attached=${view.isAttachedToWindow}")
            return "not-ready-${view.width}x${view.height}"
        }
        // Preferences arrive in Flutter logical pixels; this layer draws in px.
        densityScale = view.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        configure(options)
        if (layer != null && anchor === view && width == view.width &&
            height == bufferHeight(view)) {
            syncGeometry()
            return "ok-${label()}"
        }
        val control = try {
            view.surfaceControl
        } catch (e: Throwable) {
            Log.w(TAG, "attach: no surfaceControl", e)
            lastError = e.javaClass.simpleName
            null
        } ?: return "no-control"
        release()
        window = decor
        if (PREFER_SIBLING && createSibling(decor, view)) return "ok-sibling"
        if (createChild(control, view)) return "ok-child"
        return "create-${lastError ?: "failed"}"
    }

    fun configure(options: Any?): Boolean {
        val map = options as? Map<*, *> ?: return false
        fun number(key: String, fallback: Float, low: Float, high: Float): Float {
            val value = (map[key] as? Number)?.toFloat()
            return if (value != null && value.isFinite()) value.coerceIn(low, high) else fallback
        }
        val scale = densityScale
        fontPx = number("font", 16f, 8f, 96f) * scale
        speedPx = number("speed", 120f, 20f, 600f) * scale
        alphaByte = (255 * number("opacity", 1f, 0.05f, 1f)).toInt().coerceIn(13, 255)
        borderPx = if (map["stroke"] == true) number("border", 1.5f, 0f, 8f) * scale else 0f
        area = number("area", 1f, 0.1f, 1f)
        weight = number("weight", 500f, 100f, 900f).toInt()
        rowLimit = number("rows", 24f, 1f, 24f).toInt()
        val fps = number("fps", 60f, 15f, 144f).toInt().coerceIn(15, 144)
        frameGap = (1000L / fps).coerceAtLeast(6L)
        // A different area means a different buffer height, so rebuild lazily.
        val target = anchor
        if (target != null && (layer == null || height != bufferHeight(target))) scheduleRebuild()
        return true
    }

    fun feed(payload: Any?) {
        val map = payload as? Map<*, *> ?: return
        val text = (map["text"] as? String)?.trim().orEmpty()
        if (text.isEmpty()) return
        val tint = (map["color"] as? Number)?.toInt() ?: 0xffffff
        // The queue can sit behind the live picture; keep the same delay the
        // Flutter canvas would have used.
        val delay = ((map["delay"] as? Number)?.toLong() ?: 0L).coerceIn(0L, 20000L)
        enqueue(text, tint, delay)
    }

    fun clear() {
        items.clear()
        lanes.clear()
        if (running) idle()
    }

    fun detach() = release()

    // ---- layer creation -------------------------------------------------

    private fun bufferHeight(view: View): Int =
        (view.height * area).toInt().coerceIn(1, view.height)

    private fun createSibling(decor: View, view: SurfaceView): Boolean {
        val attached = try {
            decor.rootSurfaceControl
        } catch (e: Throwable) {
            Log.w(TAG, "sibling: no root surface control", e)
            null
        }
        // The window only exposes a surface control once it is attached.
        if (attached == null) return false
        val bufferH = bufferHeight(view)
        val sc = try {
            SurfaceControl.Builder()
                .setName(LAYER)
                .setBufferSize(view.width, bufferH)
                .setFormat(PixelFormat.TRANSLUCENT)
                .build()
        } catch (e: Throwable) {
            lastError = "sibling-" + e.javaClass.simpleName
            Log.w(TAG, "sibling: build failed", e)
            return false
        }
        val sf = try {
            Surface(sc)
        } catch (e: Throwable) {
            lastError = "sibling-surface-" + e.javaClass.simpleName
            runCatching { sc.release() }
            return false
        }
        view.getLocationOnScreen(location)
        // buildReparentTransaction is nullable: it returns null when the window
        // has no surface yet, which is a fallback case rather than an error.
        val placed = try {
            val t = attached.buildReparentTransaction(sc)
            if (t == null) {
                lastError = "sibling-no-transaction"
                Log.w(TAG, "sibling: no reparent transaction")
                false
            } else {
                t.setLayer(sc, SIBLING_Z)
                t.setPosition(sc, location[0].toFloat(), location[1].toFloat())
                t.setVisibility(sc, true)
                t.apply()
                true
            }
        } catch (e: Throwable) {
            lastError = "sibling-" + e.javaClass.simpleName
            Log.w(TAG, "sibling: reparent failed", e)
            false
        }
        if (!placed) {
            runCatching { sf.release() }
            runCatching { sc.release() }
            return false
        }
        followCount = 0
        adopt(sc, sf, view, MODE_SIBLING, view.width, bufferH, location[0], location[1])
        Log.i(TAG, "layer sibling ${view.width}x$bufferH at ${location[0]},${location[1]} font=$fontPx")
        return true
    }

    private fun createChild(control: SurfaceControl, view: SurfaceView): Boolean = try {
        val bufferH = bufferHeight(view)
        val sc = SurfaceControl.Builder()
            .setName(LAYER)
            .setParent(control)
            .setBufferSize(view.width, bufferH)
            .setFormat(PixelFormat.TRANSLUCENT)
            .build()
        val sf = Surface(sc)
        SurfaceControl.Transaction().setLayer(sc, 1).setVisibility(sc, true).apply()
        followCount = 0
        adopt(sc, sf, view, MODE_CHILD, view.width, bufferH, 0, 0)
        Log.i(TAG, "layer child ${view.width}x$bufferH font=$fontPx")
        true
    } catch (e: Throwable) {
        lastError = e.javaClass.simpleName + ": " + (e.message ?: "")
        Log.w(TAG, "child: create failed", e)
        runCatching { release() }
        false
    }

    private fun adopt(
        sc: SurfaceControl,
        sf: Surface,
        view: SurfaceView,
        newMode: Int,
        bufferWidth: Int,
        bufferHeight: Int,
        x: Int,
        y: Int,
    ) {
        layer = sc
        surface = sf
        anchor = view
        mode = newMode
        width = bufferWidth
        height = bufferHeight
        originX = x
        originY = y
        items.clear()
        lanes.clear()
        view.addOnAttachStateChangeListener(observer)
        view.addOnLayoutChangeListener(layout)
    }

    /**
     * Waits for a replacement video SurfaceView after the previous one went
     * away. Bounded, because the Dart host retries on its own and a runaway
     * loop here would rebuild the layer forever.
     */
    private fun follow(root: View) {
        if (followCount >= 3) return
        followCount++
        root.postDelayed({
            if (layer != null) return@postDelayed
            if (!root.isAttachedToWindow) return@postDelayed
            val view = findSurfaceView(root) ?: return@postDelayed
            if (!view.isAttachedToWindow || view.width <= 0 || view.height <= 0) {
                return@postDelayed
            }
            val control = runCatching { view.surfaceControl }.getOrNull() ?: return@postDelayed
            window = root
            if (!(PREFER_SIBLING && createSibling(root, view))) createChild(control, view)
            if (layer != null) followCount = 0
        }, FOLLOW_DELAY_MS)
    }

    private fun scheduleRebuild() {
        if (rebuildPosted) return
        val view = anchor ?: return
        rebuildPosted = true
        view.post {
            rebuildPosted = false
            val target = anchor
            val root = window
            if (target == null || root == null || !target.isAttachedToWindow) return@post
            val control = runCatching { target.surfaceControl }.getOrNull() ?: return@post
            val previous = mode
            release()
            window = root
            if (!(previous == MODE_SIBLING && createSibling(root, target))) {
                createChild(control, target)
            }
        }
    }

    // ---- geometry -------------------------------------------------------

    private fun syncGeometry() {
        val view = anchor ?: return
        if (!view.isAttachedToWindow || view.width <= 0 || view.height <= 0) {
            release()
            return
        }
        val bufferH = bufferHeight(view)
        view.getLocationOnScreen(location)
        if (view.width != width || bufferH != height) {
            // A rotated window or a changed area needs a fresh buffer.
            val root = window
            val previous = mode
            val control = runCatching { view.surfaceControl }.getOrNull()
            release()
            window = root
            if (root != null && view.isAttachedToWindow) {
                if (!(previous == MODE_SIBLING && createSibling(root, view))) {
                    if (control != null) createChild(control, view)
                }
            }
            return
        }
        if (location[0] == originX && location[1] == originY) return
        val sc = layer ?: return
        if (mode != MODE_SIBLING) return
        originX = location[0]
        originY = location[1]
        runCatching {
            SurfaceControl.Transaction()
                .setPosition(sc, originX.toFloat(), originY.toFloat())
                .apply()
        }.onFailure {
            Log.w(TAG, "geometry: setPosition failed", it)
            release()
        }
    }

    private fun label() = when (mode) {
        MODE_SIBLING -> "sibling"
        MODE_CHILD -> "child"
        else -> "none"
    }

    // ---- drawing --------------------------------------------------------

    private fun enqueue(text: String, tint: Int, delayMs: Long) {
        if (width <= 0 || height <= 0) return
        if (items.size >= MAX_ITEMS) return
        val paint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = fontPx
            typeface = if (Build.VERSION.SDK_INT >= 28) {
                Typeface.create(Typeface.DEFAULT, weight, false)
            } else {
                Typeface.create(Typeface.DEFAULT, if (weight >= 600) Typeface.BOLD else Typeface.NORMAL)
            }
            color = tint and 0xffffff
            alpha = alphaByte
        }
        val w = paint.measureText(text)
        if (w <= 0f || w > width) return
        val row = pickRow(w) ?: return
        val item = Item(
            text, paint, w, row, speedPx,
            (tint and 0xffffff) or (alphaByte shl 24),
            SystemClock.elapsedRealtime() + delayMs,
        )
        item.x = width.toFloat()
        items.add(item)
        while (lanes.size <= row) lanes.add(null)
        lanes[row] = item
        if (!running) {
            running = true
            lastFrame = 0L
            schedule()
        }
    }

    private fun pickRow(textWidth: Float): Int? {
        val count = rowCount
        while (lanes.size < count) lanes.add(null)
        var best: Int? = null
        var bestEnd = Float.MAX_VALUE
        val gap = textWidth * 0.08f + fontPx * 0.6f
        for (i in 0 until count) {
            val tail = lanes.getOrNull(i)
            val end = if (tail != null && tail in items) tail.x + tail.width else -1e6f
            if (end + gap > width) continue
            if (end < bestEnd) {
                bestEnd = end
                best = i
            }
        }
        return best
    }

    private fun schedule() {
        if (pump != null || !running) return
        val callback = object : Choreographer.FrameCallback {
            override fun doFrame(frameTimeNanos: Long) {
                if (pump !== this) return
                pump = null
                if (!running) return
                val now = SystemClock.elapsedRealtime()
                if (lastFrame == 0L || now - lastFrame >= frameGap) {
                    step(now)
                    draw()
                }
                if (items.isEmpty()) idle() else schedule()
            }
        }
        pump = callback
        Choreographer.getInstance().postFrameCallback(callback)
    }

    private fun step(now: Long) {
        if (lastFrame == 0L) {
            lastFrame = now
            return
        }
        val previous = lastFrame
        lastFrame = now
        val gone = ArrayList<Item>(4)
        for (item in items) {
            val from = if (item.enterAt > previous) item.enterAt else previous
            val seconds = (now - from) / 1000f
            if (seconds <= 0f) continue
            item.x -= item.speed * seconds
            if (item.x + item.width < 0f) gone.add(item)
        }
        if (gone.isEmpty()) return
        for (item in gone) {
            items.remove(item)
            val slot = lanes.getOrNull(item.row)
            if (slot === item) lanes[item.row] = null
        }
    }

    private fun draw() {
        val sf = surface ?: return
        val canvas: Canvas = try {
            sf.lockHardwareCanvas() ?: return
        } catch (e: Throwable) {
            Log.w(TAG, "draw: lock failed", e)
            release()
            return
        }
        try {
            canvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
            val count = rowCount
            val now = SystemClock.elapsedRealtime()
            for (item in items) {
                if (item.row >= count) continue
                if (now < item.enterAt) continue
                val baseline = fontPx * 0.92f + item.row * rowHeight
                if (baseline > height) continue
                if (borderPx > 0f) {
                    val stroke = item.paint
                    stroke.style = Paint.Style.STROKE
                    stroke.strokeWidth = borderPx
                    stroke.color = 0xf0000000.toInt()
                    stroke.alpha = alphaByte
                    canvas.drawText(item.text, item.x, baseline, stroke)
                }
                val paint = item.paint
                paint.style = Paint.Style.FILL
                paint.color = item.color
                paint.alpha = alphaByte
                canvas.drawText(item.text, item.x, baseline, paint)
            }
        } finally {
            runCatching { sf.unlockCanvasAndPost(canvas) }
        }
    }

    private fun idle() {
        running = false
        lastFrame = 0L
        val sf = surface ?: return
        try {
            val canvas = sf.lockHardwareCanvas() ?: return
            canvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
            sf.unlockCanvasAndPost(canvas)
        } catch (_: Throwable) {
            // A detached surface is already cleared by the system.
        }
    }

    private fun release() {
        running = false
        pump = null
        lastFrame = 0L
        items.clear()
        lanes.clear()
        anchor?.let { view ->
            runCatching { view.removeOnAttachStateChangeListener(observer) }
            runCatching { view.removeOnLayoutChangeListener(layout) }
        }
        anchor = null
        window = null
        width = 0
        height = 0
        originX = 0
        originY = 0
        val sf = surface
        surface = null
        runCatching { sf?.release() }
        val sc = layer
        layer = null
        if (sc != null && Build.VERSION.SDK_INT >= 29) {
            runCatching {
                // reparent(.., null) detaches the layer; Transaction.remove is not
                // part of the public SDK, so this is the supported equivalent.
                SurfaceControl.Transaction().reparent(sc, null).apply()
                sc.release()
            }
        }
        mode = MODE_NONE
    }

    // ---- anchoring ------------------------------------------------------

    private fun findSurfaceView(root: View?): SurfaceView? {
        if (root == null) return null
        // TvVideoPlane is the platform view that carries the video, so its own
        // SurfaceView is the only anchor that cannot be confused with the
        // Flutter surface (FlutterView also extends SurfaceView).
        var plane: SurfaceView? = null
        var best: SurfaceView? = null
        var bestArea = 0
        var other: SurfaceView? = null
        var otherArea = 0
        fun usable(view: View) = view.isAttachedToWindow && view.visibility == View.VISIBLE &&
            view.width > 0 && view.height > 0
        fun walk(view: View) {
            if (view is TvVideoPlane) {
                if (plane == null && usable(view.surface)) plane = view.surface
                return
            }
            if (view is SurfaceView) {
                if (usable(view)) {
                    val area = view.width * view.height
                    if (view.javaClass.name == "android.view.SurfaceView") {
                        if (area > bestArea) {
                            bestArea = area
                            best = view
                        }
                    } else if (area > otherArea) {
                        otherArea = area
                        other = view
                    }
                }
                return
            }
            if (view is ViewGroup) {
                for (index in 0 until view.childCount) walk(view.getChildAt(index))
            }
        }
        walk(root)
        val found = plane ?: best ?: other
        if (found != null) Log.i(TAG, "anchor ${found.width}x${found.height} ${found.javaClass.name}")
        return found
    }
}

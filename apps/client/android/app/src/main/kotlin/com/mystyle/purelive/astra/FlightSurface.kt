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
import android.util.Log
import android.text.TextPaint
import android.view.Choreographer
import android.view.Surface
import android.view.SurfaceControl
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup

/**
 * Draws flight danmaku on a SurfaceControl layer parented to the live video
 * SurfaceView.
 *
 * A SurfaceView owns its own layer, so the Flutter surface only needs a frame
 * when the user interacts. Scrolling danmaku inside that surface forces a
 * full-screen RGBA submission on every frame, and the compositor can no longer
 * keep the video layer static. Rendering the same text here keeps the Flutter
 * surface still: the video layer stays a direct hardware plane and this layer
 * adds only the glyphs it actually draws.
 */
internal object FlightSurface {
    private const val TAG = "AstraFlights"
    private const val LAYER = "astra-flight-danmaku"
    private const val MAX_ITEMS = 160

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
    private var parent: SurfaceView? = null
    private var width = 0
    private var height = 0

    private var fontPx = 48f
    private var speedPx = 360f
    private var alphaByte = 255
    private var borderPx = 0f
    private var area = 1f
    private var weight = 500
    private var rowLimit = 24
    private var frameGap = 16L

    private var running = false
    private var lastFrame = 0L
    private var pump: Choreographer.FrameCallback? = null
    private val items = ArrayList<Item>(96)
    private val lanes = ArrayList<Item?>(24)

    private val rowHeight get() = fontPx * 1.42f
    private val rowCount get() = ((height * area - fontPx * 0.35f) / rowHeight)
        .toInt().coerceIn(1, 24).coerceAtMost(rowLimit)

    private val observer = object : View.OnAttachStateChangeListener {
        override fun onViewAttachedToWindow(v: View) {}
        override fun onViewDetachedFromWindow(v: View) {
            if (parent === v) release()
        }
    }

    private var lastError: String? = null

    /** Returns "ok" or the reason the layer could not be created, so the Dart
     * side can show it without a logcat session. */
    fun attach(activity: Activity, options: Any?): String {
        if (Build.VERSION.SDK_INT < 29) return "sdk-${Build.VERSION.SDK_INT}"
        val root = activity.window?.decorView ?: return "no-window"
        // FlutterView extends SurfaceView, so the widest SurfaceView in the tree
        // is usually the Flutter surface itself. Hanging the layer there would
        // put the danmaku back inside the surface we are trying to keep still.
        val view = findSurfaceView(root)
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
        if (layer != null && parent === view && width == view.width && height == view.height) return "ok"
        val control = try { view.surfaceControl } catch (e: Throwable) {
            Log.w(TAG, "attach: no surfaceControl", e)
            lastError = e.javaClass.simpleName
            null
        } ?: return "no-control"
        release()
        return if (create(control, view)) "ok" else "create-${lastError ?: "failed"}"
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

    private var densityScale = 1f

    private fun create(control: SurfaceControl, view: SurfaceView): Boolean = try {
        val sc = SurfaceControl.Builder()
            .setName(LAYER)
            .setParent(control)
            .setBufferSize(view.width, view.height)
            .setFormat(PixelFormat.TRANSLUCENT)
            .build()
        val sf = Surface(sc)
        SurfaceControl.Transaction().setLayer(sc, 1).setVisibility(sc, true).apply()
        layer = sc
        surface = sf
        parent = view
        width = view.width
        height = view.height
        items.clear()
        lanes.clear()
        view.addOnAttachStateChangeListener(observer)
        Log.i(TAG, "layer created ${view.width}x${view.height} font=$fontPx speed=$speedPx")
        true
    } catch (e: Throwable) {
        Log.w(TAG, "create failed", e)
        lastError = e.javaClass.simpleName + ": " + (e.message ?: "")
        release()
        false
    }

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
        } catch (_: Throwable) {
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
                    val paint = item.paint
                    paint.style = Paint.Style.STROKE
                    paint.strokeWidth = borderPx
                    paint.color = 0xf0000000.toInt()
                    paint.alpha = alphaByte
                    canvas.drawText(item.text, item.x, baseline, paint)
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
            // A detached Surface is already cleared by the system.
        }
    }

    private fun release() {
        running = false
        pump = null
        lastFrame = 0L
        items.clear()
        lanes.clear()
        parent?.let { view -> runCatching { view.removeOnAttachStateChangeListener(observer) } }
        parent = null
        width = 0
        height = 0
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
    }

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

package com.mystyle.purelive.astra

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.graphics.Color
import android.graphics.Rect
import android.os.Build
import android.view.SurfaceControl
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import io.flutter.embedding.android.FlutterSurfaceView

/**
 * The video plane as a window-level SurfaceView.
 *
 * Flutter keeps the opaque UI and the flying danmaku; this view owns its own
 * SurfaceControl layer, ordered explicitly below the Flutter surface, so the
 * picture never enters Flutter's raster path: no platform view, no hybrid
 * composition, nothing for HCPP to composite.
 *
 * Android 10 added the public SurfaceControl handle on SurfaceView; older
 * devices keep the platform-view path and never reach this class.
 */
internal class VideoLayerHost(context: Context) {
    val view = SurfaceView(context).apply {
        setBackgroundColor(Color.BLACK)
        isFocusable = false
        isClickable = false
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
    }

    private var bounds = Rect(0, 0, 1, 1)

    // Ordering needs both SurfaceControls to exist; the surface may arrive after
    // the view is added, and Flutter may recreate its own surface on an engine
    // restart. Re-assert the order whenever ours is (re)created.
    private val watcher = object : SurfaceHolder.Callback {
        override fun surfaceCreated(holder: SurfaceHolder) = order()

        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = order()

        override fun surfaceDestroyed(holder: SurfaceHolder) = Unit
    }

    val supported: Boolean get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

    /** Adds the surface to the activity window, below the Flutter surface. */
    fun attach(): Boolean {
        if (!supported) return false
        val root = contentRoot() ?: return false
        if (view.parent === root) {
            order()
            return true
        }
        (view.parent as? ViewGroup)?.removeView(view)
        if (!watched) {
            watched = true
            view.holder.addCallback(watcher)
        }
        root.addView(view, 0, ViewGroup.LayoutParams(bounds.width(), bounds.height()))
        view.x = bounds.left.toFloat()
        view.y = bounds.top.toFloat()
        order()
        return true
    }

    /**
     * Rect in physical pixels of the Flutter view, which is where Dart sees the
     * player. Both views live in the same window, so the rect is shifted by the
     * difference between their screen origins before it becomes a child layout.
     */
    fun place(left: Int, top: Int, width: Int, height: Int) {
        val origin = offset()
        val x = left + origin[0]
        val y = top + origin[1]
        val next = Rect(x, y, x + width.coerceAtLeast(1), y + height.coerceAtLeast(1))
        if (next == bounds) return
        bounds = next
        val params = view.layoutParams ?: return
        if (params.width == next.width() && params.height == next.height()) {
            view.x = next.left.toFloat()
            view.y = next.top.toFloat()
            return
        }
        params.width = next.width()
        params.height = next.height()
        view.layoutParams = params
        view.x = next.left.toFloat()
        view.y = next.top.toFloat()
        order()
    }

    fun show() {
        if (view.visibility != View.VISIBLE) view.visibility = View.VISIBLE
        order()
    }

    fun hide() {
        if (view.visibility != View.GONE) view.visibility = View.GONE
    }

    private var watched = false

    fun detach() {
        (view.parent as? ViewGroup)?.removeView(view)
    }

    /**
     * Push the layer below the Flutter surface. Both live at the same depth in
     * the window, where the Flutter surface sits at z 0, so a negative z is
     * enough and needs no setup on their side. Ordering stays best effort: the
     * picture is still watchable if the transaction is rejected, it would just
     * cover the Flutter UI instead of sitting underneath it.
     */
    private fun order() {
        if (!supported) return
        val mine = view.surfaceControl ?: return
        try {
            val transaction = SurfaceControl.Transaction()
            transaction.setLayer(mine, -1)
            transaction.setVisibility(mine, true)
            transaction.apply()
        } catch (_: RuntimeException) {
            // Keep the default stacking rather than losing the picture.
        }
    }

    private fun flutterSurface(view: View? = activity()?.window?.decorView): FlutterSurfaceView? {
        if (view == null) return null
        if (view is FlutterSurfaceView) return view
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                flutterSurface(view.getChildAt(i))?.let { return it }
            }
        }
        return null
    }

    private fun activity(): Activity? {
        var context: Context? = view.context
        while (context is ContextWrapper) {
            if (context is Activity) return context
            context = context.baseContext
        }
        return null
    }

    private fun contentRoot(): ViewGroup? = activity()?.findViewById(android.R.id.content)

    /** Flutter's origin relative to our parent, in physical pixels. */
    private fun offset(): IntArray {
        val root = contentRoot()
        val flutter = flutterSurface()
        if (root == null || flutter == null) return IntArray(2)
        val rootAt = IntArray(2)
        val flutterAt = IntArray(2)
        root.getLocationOnScreen(rootAt)
        flutter.getLocationOnScreen(flutterAt)
        return intArrayOf(flutterAt[0] - rootAt[0], flutterAt[1] - rootAt[1])
    }
}

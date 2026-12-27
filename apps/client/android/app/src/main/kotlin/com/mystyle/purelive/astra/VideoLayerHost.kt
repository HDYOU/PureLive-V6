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
        root.addView(view, ViewGroup.LayoutParams(bounds.width(), bounds.height()))
        view.x = bounds.left.toFloat()
        view.y = bounds.top.toFloat()
        order()
        return true
    }

    /** Rect in physical pixels of the activity window. */
    fun place(left: Int, top: Int, width: Int, height: Int) {
        val next = Rect(left, top, left + width.coerceAtLeast(1), top + height.coerceAtLeast(1))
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
     * Below the Flutter surface, above whatever is behind the activity. The
     * layer is relative to Flutter's own layer rather than to the window, so
     * the order survives window re-creation and PiP transitions.
     */
    private fun order() {
        if (!supported) return
        val mine = view.surfaceControl ?: return
        val theirs = flutterSurface()?.surfaceControl ?: return
        runCatching {
            SurfaceControl.Transaction()
                .setRelativeLayer(mine, theirs, -1)
                .setVisibility(mine, true)
                .apply()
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
}

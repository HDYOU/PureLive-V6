package com.mystyle.purelive.astra

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.TextPaint
import android.view.View
import java.io.File
import java.util.concurrent.ForkJoinPool
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Uses only the room's accepted events and app-owned resources.
 * No separate network, font download or chat session. */
internal class OverlayComments(context: Context) : View(context) {
    private class Line(
        val id: Long, val label: OverlayLabel, val color: Int, val span: Float, val row: Int,
        val start: Long, val fixed: Boolean, val expires: Long, val bitmap: Bitmap?,
    )

    private companion object {
        val imported=Regex("""face-[0-9a-f]{64}\.(ttf|otf)""")
        val installed=Regex("""catalogue/[0-9a-f]{40}/[a-zA-Z0-9_-]{1,70}/[a-zA-Z0-9][a-zA-Z0-9_. -]*\.(?i:ttf|otf)""")

        fun loadFace(files: File,key: String): Typeface? {
            if (Build.VERSION.SDK_INT<26 || key.length>400 ||
                !(imported.matches(key) || installed.matches(key))) return null
            val face=File(files.canonicalFile,"astra-v1/fonts/"+key)
            if (face.canonicalFile!=face || !face.isFile || face.length() !in 16L..67108864L) return null
            return Typeface.Builder(face).build()
        }
    }

    private var selection=0L
    private var family: Typeface?=null
    private val pool=BitmapPool()
    private val art=OverlayArt(pool)
    private val ink=TextPaint(Paint.ANTI_ALIAS_FLAG)
    private val crayon=Canvas()
    private val live=HashSet<Long>(24)
    private val lines=ArrayList<Line>(20)
    private var density=1f
    private var baseline=0f
    private var pitch=0f
    private var speed=0f
    private var border=0f
    private var alphaByte=255
    private var maxLines=0
    private var rows=0
    private var reverse=false
    private var frameLimit=30
    private var checkRateAt=0L
    private var frameDelay=0L
    private var holdMs=6000L
    private var ready=false
    private var running=true
    private var scheduled=false
    private var plain=false
    private var bandRatio=.5f
    private val tick=Runnable {
        scheduled=false
        if (running && lines.isNotEmpty() && isAttachedToWindow) refresh()
    }

    init {
        importantForAccessibility=IMPORTANT_FOR_ACCESSIBILITY_NO
        isClickable=false
        isFocusable=false
    }

    // Called once when binding the room. The first line waits for the
    // choice so that glyph metrics cannot change underneath a live span.
    fun selectFont(key: String,done: ()->Unit) {
        val ticket=++selection
        fun finish(face: Typeface?) {
            if (selection==ticket && isAttachedToWindow && family!==face) {
                reset()
                family=face
            }
            done()
        }
        if (key.isEmpty() || Build.VERSION.SDK_INT<26) {
            finish(null)
            return
        }
        val files=context.filesDir
        val main=Handler(Looper.getMainLooper())
        try {
            ForkJoinPool.commonPool().execute {
                val face=try { loadFace(files,key) }
                    catch (_: Exception) { null }
                    catch (_: OutOfMemoryError) { null }
                main.post { finish(face) }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            finish(null)
        }
    }

    fun trim() {
        art.trim()
        pool.trim()
        invalidate()
    }

    fun visiblePlayback(enabled: Boolean) {
        running=enabled
        if (!enabled) reset()
    }

    private fun reset() {
        releaseLines()
        art.clear()
        pool.trim()
        ready=false
        removeCallbacks(tick)
        scheduled=false
        invalidate()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        applyBand()
    }

    override fun onDetachedFromWindow() {
        selection++
        family=null
        ink.typeface=null
        reset()
        pool.trim()
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(w: Int,h: Int,oldw: Int,oldh: Int) {
        super.onSizeChanged(w,h,oldw,oldh)
        // Never transplant a portrait row onto a newly sized landscape lane.
        reset()
    }

    // The danmaku band is a slice of the host window, not the whole surface: a
    // smaller view means less work to record, rasterise and upload per frame.
    private fun bandTarget(): Int {
        val host=(parent as? View)?.height?.takeIf { it>0 }
            ?: resources.displayMetrics.heightPixels
        return (host*bandRatio).toInt().coerceIn(1, max(1,host))
    }

    private fun applyBand() {
        // The host window has no size before its first layout pass.
        if ((parent as? View)?.height?.let { it>0 } != true) return
        val target=bandTarget()
        val params=layoutParams ?: return
        if (params.height==target) return
        params.height=target
        layoutParams=params
    }

    // Only the band can change, so the dirty rect never covers the video.
    private fun refresh() {
        val bottom=(baseline+rows*pitch+border).toInt().coerceIn(1, max(1,height))
        invalidate(0, 0, width, bottom)
    }

    private fun configure(options: Map<*,*>) {
        fun number(key: String, fallback: Float, low: Float, high: Float): Float {
            val value=(options[key] as? Number)?.toFloat()
            return if (value!=null && value.isFinite()) value.coerceIn(low,high) else fallback
        }
        density=resources.displayMetrics.density
        val factor=if (options["pipDanmakuAutoScale"]==true)
            (width/(350f*density)).coerceIn(.65f,2f) else 1f
        val font=number("pipDanmakuFontSize",12f,8f,24f)
        ink.textSize=max(min(10f,font),font*factor)*density
        val weight=number("pipDanmakuFontWeight",500f,100f,900f).roundToInt()
        val face=family ?: Typeface.DEFAULT
        ink.typeface=if (Build.VERSION.SDK_INT>=28) Typeface.create(face,weight,false)
            else Typeface.create(face,if (weight>=600) Typeface.BOLD else Typeface.NORMAL)
        alphaByte=(255*number("pipDanmakuOpacity",.9f,.1f,1f)).roundToInt()
        border=if (options["enableDanmakuStroke"]==true)
            number("danmakuFontBorder",1.5f,0f,4f)*density else 0f
        ink.strokeWidth=2*border
        ink.strokeJoin=Paint.Join.ROUND
        val metric=ink.fontMetrics
        val lineHeight=max(metric.bottom-metric.top,ink.textSize*1.25f)
        baseline=border+(lineHeight-metric.top-metric.bottom)/2f
        pitch=lineHeight+2*border+2*density
        plain=options["pipDanmaNoEmojiMode"]==true
        bandRatio=number("pipDanmakuArea",.5f,.1f,1f)
        applyBand()
        val band=bandTarget()
        rows=(band/pitch).toInt().coerceIn(if (band.toFloat()>=pitch) 1 else 0,20)
        speed=number("pipDanmakuSpeed",90f,20f,400f)*density*factor/1000f
        reverse=options["danmakuReverse"]==true
        maxLines=number("pipDanmakuMaxVisibleCount",6f,1f,20f).toInt()
        holdMs=number("danmakuFixedSeconds",6f,3f,15f).toLong()*1000
        frameLimit=number("frameLimit",30f,15f,240f).roundToInt()
        checkRateAt=0L
        ready=true
    }

    private fun releaseLine(line: Line) {
        line.bitmap?.let { pool.release(it) }
    }

    private fun releaseLines() {
        for (line in lines) releaseLine(line)
        lines.clear()
    }

    private fun retainArt() {
        live.clear()
        for (line in lines) live.addAll(line.label.ids)
        art.retain(live)
    }

    /** Drops expired rows. Scans by index, so no iterator or set is allocated. */
    private fun prune(now: Long): Boolean {
        var removed=false
        for (index in lines.indices.reversed()) {
            if (lines[index].expires<=now) {
                releaseLine(lines.removeAt(index))
                removed=true
            }
        }
        if (removed) retainArt()
        return removed
    }

    fun needed(data: Map<*,*>): List<Long> {
        if (plain) return emptyList()
        return art.missing((data["art"] as? Number)?.toLong())
    }

    fun receive(data: Map<*,*>) {
        if (data["clear"]==true) reset()
        if (!running || !isAttachedToWindow || width<1 || height<1) return
        val now=SystemClock.uptimeMillis()
        if (prune(now)) refresh()
        val frame=(data["art"] as? Number)?.toLong()
        if (frame!=null) {
            // Plain mode never subscribes to pictures, so no frame is stored.
            if (!plain && art.accept(frame,data,now)) refresh()
            return
        }
        val remove=data["remove"] as? List<*>
        if (!remove.isNullOrEmpty()) {
            for (index in lines.indices.reversed()) {
                val id=lines[index].id
                if (remove.any { (it as? Number)?.toLong()==id }) {
                    releaseLine(lines.removeAt(index))
                }
            }
            retainArt()
            refresh()
        }
        val raw=data["text"] as? String ?: return
        if (raw.isBlank() || raw.length>1024) return
        val id=(data["number"] as? Number)?.toLong() ?: return
        val style=data["style"] as? Map<*,*> ?: return
        if (!ready) configure(style)
        if (rows<=0) return
        if (lines.size>=maxLines) return
        val color=((data["color"] as? Number)?.toInt() ?: Color.WHITE) and 0x00ffffff
        ink.style=Paint.Style.FILL
        val text=art.decorate(raw,data["slots"] as? List<*>,ink,plain)
        fun add(fixed: Boolean,lower: Boolean=false) {
            if (lines.size>=maxLines) return
            val range=if (lower) rows-1 downTo 0 else 0 until rows
            // A fixed line occupies a whole row. All scrolling items in
            // this window advance at the same speed in display pixels.
            val row=range.firstOrNull { slot ->
                lines.none { other -> other.row==slot && (fixed || other.fixed ||
                    (now-other.start)*speed<other.span+8*density) }
            } ?: return
            val room=if (fixed) width-2*border-4*density else width*4f
            if (room<=0) return
            val label=art.layout(text,ink,room) ?: return
            val span=label.width+2*border
            // The line never changes once it is laid out, so its pixels are
            // rasterised once. Every frame afterwards is one drawBitmap.
            val bitmap=raster(label,span,color) ?: return
            val life=if (fixed) holdMs else ((span+width)/speed).toLong()+1
            lines.add(Line(id,label,color,span,row,now,fixed,now+life,bitmap))
        }
        if (data["top"]==true) add(true)
        if (data["bottom"]==true) add(true,true)
        if (data["scroll"]==true) add(false)
        retainArt()
        // A fixed row may have queued its expiry several seconds ahead.
        // A new scrolling item must wake that sleeping canvas immediately.
        if (lines.isNotEmpty()) refresh()
    }

    private fun raster(label: OverlayLabel,span: Float,color: Int): Bitmap? {
        val w=ceil(span).toInt().coerceAtLeast(1)
        val h=ceil(pitch).toInt().coerceAtLeast(1)
        val bitmap=pool.obtain(w,h) ?: return null
        try {
            bitmap.eraseColor(Color.TRANSPARENT)
            crayon.setBitmap(bitmap)
            if (border>0f) {
                ink.style=Paint.Style.STROKE
                ink.strokeWidth=2*border
                ink.color=Color.BLACK
                ink.alpha=(alphaByte*.85f).roundToInt()
                label.draw(crayon,border,baseline,ink)
            }
            ink.style=Paint.Style.FILL
            ink.color=color or Color.BLACK
            ink.alpha=alphaByte
            label.draw(crayon,border,baseline,ink)
        } catch (_: RuntimeException) {
            pool.release(bitmap)
            return null
        } finally {
            crayon.setBitmap(null)
        }
        return bitmap
    }

    // Flutter does not drive this window in the background. Use the
    // display hosting the view and the same whole-refresh rule as the room.
    private fun sampleCadence(now: Long) {
        if (now<checkRateAt) return
        val hz=display?.refreshRate?.takeIf { it.isFinite() && it in 1f..1000f }?.toDouble() ?: 60.0
        val stride=max(1,kotlin.math.ceil(hz/frameLimit-.02).toInt())
        frameDelay=if (stride==1) 0L else kotlin.math.ceil((stride-.5)*1000/hz).toLong()
        checkRateAt=now+500L
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (!running || lines.isEmpty()) return
        // A bitmap handed back this frame may still sit in the display list of
        // the frame before it; the pool only reissues it from the next one on.
        pool.advance()
        val now=SystemClock.uptimeMillis()
        sampleCadence(now)
        prune(now)
        if (lines.isEmpty()) return
        val nextFrame=art.advance(now)
        var delay=if (nextFrame==Long.MAX_VALUE) Long.MAX_VALUE else max(nextFrame,frameDelay)
        for (line in lines) {
            // Expiry drives the wakeup even for a row that is off screen now.
            delay=min(delay,if (line.fixed) line.expires-now else frameDelay)
            val distance=(now-line.start)*speed
            val x=border+when {
                line.fixed -> (width-line.span)/2f
                reverse -> distance-line.span
                else -> width-distance
            }
            if (x+line.span+border<=0f || x-border>=width.toFloat()) continue
            val bitmap=line.bitmap ?: continue
            canvas.drawBitmap(bitmap,x-border,line.row*pitch,null)
        }
        if (scheduled) {
            removeCallbacks(tick)
            scheduled=false
        }
        if (delay!=Long.MAX_VALUE) {
            scheduled=true
            // Count time in traversal toward the interval. Starting a full
            // timer after painting can miss a whole refresh on each step.
            val vsync=drawingTime.takeIf { it in 1L..now } ?: now
            val base=if (delay==frameDelay) vsync else now
            val left=delay-(SystemClock.uptimeMillis()-base)
            if (left<=0L) postOnAnimation(tick) else postOnAnimationDelayed(tick,left)
        }
    }
}

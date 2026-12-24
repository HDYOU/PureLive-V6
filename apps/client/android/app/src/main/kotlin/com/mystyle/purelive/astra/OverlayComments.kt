package com.mystyle.purelive.astra

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.text.TextPaint
import android.util.Log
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
    /** Everything the raster step needs, frozen. The worker never reads a
     * field the UI thread may be rewriting under it. */
    private class Style(textSize: Float, val border: Float, val baseline: Float,
                        val pitch: Float, val alpha: Int, source: TextPaint) {
        val ink=TextPaint(source)
        init {
            this.ink.textSize=textSize
            this.ink.style=Paint.Style.FILL
            this.ink.strokeWidth=2*border
            this.ink.strokeJoin=Paint.Join.ROUND
        }
    }

    /** One set of pixels shared by every line with the same text, size and
     * colour. Held until no row refers to it, so a burst of identical
     * messages rasterises once instead of once per message. */
    private class Shared(var bitmap: Bitmap?, var refs: Int, var seen: Long)

    /** Mutable so a retired row can be handed back and reused. [gen] guards
     * the asynchronous raster: a result is only applied to the row that
     * asked for it, never to whatever occupies the slot now. */
    private class Line {
        var id=0L
        var gen=0L
        var label: OverlayLabel?=null
        var color=0
        var span=0f
        var row=0
        var start=0L
        var fixed=false
        var expires=0L
        var key: String?=null
        var shared: Shared?=null
        @Volatile var bitmap: Bitmap?=null
    }

    private companion object {
        /** How long a lane may stay empty before the band gives the space back.
         * Relayout is cheap but not free: rebuilding the display list twice a
         * second in a quiet room would cost more than the empty lanes. */
        const val SHRINK_MS=600L
        const val TAG="DanmakuPerf"
        const val BUDGET_MS=32L
        const val MERGE_MS=900L
        const val SHARED_CAP=64
        const val IDLE_CAP=24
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
    // Pixel storage shrinks on devices that would otherwise GC under it.
    private val pool=BitmapPool(
        (Runtime.getRuntime().maxMemory()/24).coerceIn(2L*1024*1024,8L*1024*1024).toInt())
    private val art=OverlayArt(pool)
    private val ink=TextPaint(Paint.ANTI_ALIAS_FLAG)
    private val crayon=Canvas()
    private val board=Canvas()
    private val brush=Paint(Paint.FILTER_BITMAP_FLAG)
    private val live=HashSet<Long>(24)
    private val lines=ArrayList<Line>(20)
    private val idle=ArrayDeque<Line>()
    private val shared=HashMap<String,Shared>(32)
    private val recent=HashMap<String,Long>(48)
    private val pending=ArrayDeque<Line>()
    private var draining=false
    private var style: Style?=null
    private var density=1f
    private var baseline=0f
    private var pitch=0f
    private var speed=0f
    private var border=0f
    private var alphaByte=255
    private var maxLines=0
    private var rows=0
    private var shown=0
    private var shrinkAt=0L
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
    private var debugCost=false
    private var frames=0L
    private var hits=0L
    private var misses=0L
    private var drops=0L
    private var spentNs=0L
    private var pruneNs=0L
    private var advNs=0L
    private var blitNs=0L
    private var layoutNs=0L
    private var layoutCount=0L
    private var reportAt=0L
    private val posting=Handler(Looper.getMainLooper())
    private val worker by lazy {
        HandlerThread("danmaku-raster",Process.THREAD_PRIORITY_BACKGROUND).apply { start() }
    }
    private val mixer by lazy { Handler(worker.looper) }

    private val tick=Runnable {
        scheduled=false
        if (running && lines.isNotEmpty() && isAttachedToWindow) refresh()
    }

    /** One queue drained with a time budget, so a burst of messages cannot
     * block the worker for a whole second. */
    private val drain: Runnable = object : Runnable {
        override fun run() {
            val began=SystemClock.uptimeMillis()
            while (true) {
                val line=synchronized(pending) { pending.removeFirstOrNull() } ?: break
                val frozen=style
                if (frozen==null || line.label==null) continue
                val gen=line.gen
                val key=line.key
                val bitmap=bleach(line,frozen) ?: continue
                posting.post { commit(line,gen,key,bitmap) }
                if (SystemClock.uptimeMillis()-began>BUDGET_MS) break
            }
            val more=synchronized(pending) {
                if (pending.isEmpty()) { draining=false; false } else true
            }
            if (more) mixer.post(this)
        }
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
        // Only rows nobody draws from may go; the rest are still on screen.
        val entries=shared.entries.iterator()
        while (entries.hasNext()) {
            val item=entries.next().value
            if (item.refs<=0) {
                item.bitmap?.let { pool.release(it) }
                item.bitmap=null
                entries.remove()
            }
        }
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
        recent.clear()
        pool.trim()
        ready=false
        shown=0
        shrinkAt=0L
        removeCallbacks(tick)
        scheduled=false
        invalidate()
    }

    /** Drops cached pixels for rows nobody draws from any more. A row still
     * on screen keeps its entry, so its bitmap is never recycled underneath
     * the next frame. */
    private fun dropShared() {
        val entries=shared.entries.iterator()
        while (entries.hasNext()) {
            val item=entries.next().value
            if (item.refs>0) continue
            item.bitmap?.let { pool.release(it) }
            item.bitmap=null
            entries.remove()
        }
        recent.clear()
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
        synchronized(pending) { pending.clear() }
        dropShared()
        pool.trim()
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(w: Int,h: Int,oldw: Int,oldh: Int) {
        super.onSizeChanged(w,h,oldw,oldh)
        // Height now follows the lane count, so a height-only pass must keep
        // the live rows. Width decides where a row starts and how far a span
        // travels, so that one still invalidates every cached span.
        if (w!=oldw || oldw==0) {
            // Never transplant a portrait row onto a newly sized landscape lane.
            reset()
            applyBand()
        }
    }

    // The danmaku band is a slice of the host window, not the whole surface: a
    // smaller view means less work to record, rasterise and upload per frame.
    private fun bandTarget(): Int {
        val host=(parent as? View)?.height?.takeIf { it>0 }
            ?: resources.displayMetrics.heightPixels
        return (host*bandRatio).toInt().coerceIn(1, max(1,host))
    }

    /** Height for [shown] lanes, never past the area the user allowed. Before
     * the first configure there is no metrics yet, so the whole band is used. */
    private fun bandHeight(limit: Int): Int {
        if (pitch<=0f || shown<=0) return limit
        return ceil(shown*pitch).toInt().coerceIn(1,limit)
    }

    private fun applyBand() {
        // The host window has no size before its first layout pass.
        if ((parent as? View)?.height?.let { it>0 } != true) return
        val params=layoutParams ?: return
        val target=bandHeight(bandTarget())
        if (params.height==target) return
        params.height=target
        layoutParams=params
    }

    /** Highest lane in use plus one, ignoring gaps left by fixed rows. */
    private fun used(): Int {
        var top=0
        for (line in lines) if (line.row>=top) top=line.row+1
        return top
    }

    /** Grows the band the moment a lane is taken, so the new row is inside the
     * view on the frame it first paints. Shrinking waits for settle(): the
     * lanes it gives back may still be needed by the next message. */
    private fun grow() {
        if (rows<=0) return
        val want=used().coerceIn(1,rows)
        if (want<=shown) return
        shown=want
        shrinkAt=SystemClock.uptimeMillis()+SHRINK_MS
        applyBand()
        invalidate()
    }

    /** Gives empty lanes back once the band has stayed quiet. Only lanes above
     * the highest occupied row are ever dropped, so nothing on screen moves. */
    private fun settle(now: Long) {
        if (rows<=0 || shown<=1) return
        val want=used().coerceIn(1,rows)
        if (want>=shown) { shrinkAt=now+SHRINK_MS; return }
        if (now<shrinkAt) {
            // Once the last lane empties nothing else wakes the canvas, so the
            // pending shrink has to schedule its own wakeup.
            if (lines.isEmpty()) {
                posting.postDelayed({ settle(SystemClock.uptimeMillis()) }, shrinkAt-now+16L)
            }
            return
        }
        shown=want
        posting.post {
            applyBand()
            invalidate()
        }
    }

    // The view is exactly the band now, so the whole of it may be repainted.
    private fun refresh() {
        if (width<=0 || height<=0) return
        invalidate(0, 0, width, height)
    }

    /** Asks for the next frame under the frame budget instead of one repaint
     * per event. A busy room posts dozens of lines a second, and letting each
     * of them invalidate pinned the window to the refresh rate: the ceiling
     * the cadence sampler computes was only ever applied to the timer. */
    private fun wake() {
        if (scheduled) return
        scheduled=true
        if (frameDelay<=0L) postOnAnimation(tick) else postOnAnimationDelayed(tick,frameDelay)
    }

    /** Reconfigures only what changed. Opacity is applied when blitting, so a
     * slider move repaints without rebuilding a single bitmap; anything that
     * changes glyph metrics has to retire the cached pixels. */
    private fun configure(options: Map<*,*>) {
        fun number(key: String, fallback: Float, low: Float, high: Float): Float {
            val value=(options[key] as? Number)?.toFloat()
            return if (value!=null && value.isFinite()) value.coerceIn(low,high) else fallback
        }
        density=resources.displayMetrics.density
        val factor=if (options["pipDanmakuAutoScale"]==true)
            (width/(350f*density)).coerceIn(.65f,2f) else 1f
        val font=number("pipDanmakuFontSize",12f,8f,24f)
        val size=max(min(10f,font),font*factor)*density
        val weight=number("pipDanmakuFontWeight",500f,100f,900f).roundToInt()
        val face=family ?: Typeface.DEFAULT
        val typed=if (Build.VERSION.SDK_INT>=28) Typeface.create(face,weight,false)
            else Typeface.create(face,if (weight>=600) Typeface.BOLD else Typeface.NORMAL)
        val alpha=(255*number("pipDanmakuOpacity",.9f,.1f,1f)).roundToInt()
        val width2=if (options["enableDanmakuStroke"]==true)
            number("danmakuFontBorder",1.5f,0f,4f)*density else 0f
        debugCost=options["pipDanmakuDebugCost"]==true
        plain=options["pipDanmaNoEmojiMode"]==true
        reverse=options["danmakuReverse"]==true
        speed=number("pipDanmakuSpeed",90f,20f,400f)*density*factor/1000f
        maxLines=number("pipDanmakuMaxVisibleCount",6f,1f,20f).toInt()
        holdMs=number("danmakuFixedSeconds",6f,3f,15f).toLong()*1000
        frameLimit=number("frameLimit",30f,15f,240f).roundToInt()
        checkRateAt=0L
        // Only opacity moved: keep every rasterised row and just repaint.
        val frozen=style
        if (frozen!=null && frozen.alpha!=alpha && frozen.pitch==pitch &&
            ink.textSize==size && ink.typeface==typed && border==width2) {
            alphaByte=alpha
            style=Style(size,width2,baseline,pitch,alpha,ink)
            ready=true
            invalidate()
            return
        }
        ink.textSize=size
        ink.typeface=typed
        alphaByte=alpha
        border=width2
        ink.strokeWidth=2*border
        ink.strokeJoin=Paint.Join.ROUND
        val metric=ink.fontMetrics
        val lineHeight=max(metric.bottom-metric.top,ink.textSize*1.25f)
        baseline=border+(lineHeight-metric.top-metric.bottom)/2f
        pitch=lineHeight+2*border+2*density
        bandRatio=number("pipDanmakuArea",.5f,.1f,1f)
        val band=bandTarget()
        rows=(band/pitch).toInt().coerceIn(if (band.toFloat()>=pitch) 1 else 0,20)
        // A resize or a font change invalidates the previous lane count.
        shown=shown.coerceIn(0,rows)
        shrinkAt=0L
        applyBand()
        // Row height changed, so every cached line is the wrong size.
        if (frozen!=null && frozen.pitch!=pitch) dropShared()
        style=Style(size,width2,baseline,pitch,alpha,ink)
        ready=true
    }

    private fun obtainLine(): Line = idle.removeFirstOrNull() ?: Line()

    private fun releaseLine(line: Line) {
        val holder=line.shared
        if (holder!=null) {
            if (holder.refs>0) holder.refs--
            if (holder.refs<=0) holder.seen=SystemClock.uptimeMillis()
        } else {
            // Pixels owned by this row alone go straight back to the pool.
            line.bitmap?.let { pool.release(it) }
        }
        line.shared=null
        line.bitmap=null
        line.label=null
        line.key=null
        line.gen++
        if (idle.size<IDLE_CAP) idle.addLast(line)
    }

    private fun releaseLines() {
        for (line in lines) releaseLine(line)
        lines.clear()
    }

    private fun retainArt() {
        live.clear()
        for (line in lines) line.label?.let { live.addAll(it.ids) }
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

    /** Rasterises on the worker. Pixels carry the glyph colour but never the
     * opacity, so the same bitmap serves every opacity setting. */
    private fun bleach(line: Line,frozen: Style): Bitmap? {
        val label=line.label ?: return null
        val w=ceil(line.span).toInt().coerceAtLeast(1)
        val h=ceil(frozen.pitch).toInt().coerceAtLeast(1)
        val bitmap=pool.obtain(w,h) ?: return null
        try {
            bitmap.eraseColor(Color.TRANSPARENT)
            board.setBitmap(bitmap)
            val paint=frozen.ink
            if (frozen.border>0f) {
                paint.style=Paint.Style.STROKE
                paint.strokeWidth=2*frozen.border
                paint.color=Color.BLACK
                label.draw(board,frozen.border,frozen.baseline,paint)
            }
            paint.style=Paint.Style.FILL
            paint.strokeWidth=0f
            paint.color=line.color or Color.BLACK
            label.draw(board,frozen.border,frozen.baseline,paint)
        } catch (_: RuntimeException) {
            pool.release(bitmap)
            return null
        } catch (_: OutOfMemoryError) {
            pool.release(bitmap)
            return null
        } finally {
            board.setBitmap(null)
        }
        return bitmap
    }

    /** Emoji slots reach into the picture store, which the UI thread owns, so
     * those few rows are still rasterised inline. */
    private fun bleachNow(line: Line): Bitmap? {
        val label=line.label ?: return null
        val w=ceil(line.span).toInt().coerceAtLeast(1)
        val h=ceil(pitch).toInt().coerceAtLeast(1)
        val bitmap=pool.obtain(w,h) ?: return null
        try {
            bitmap.eraseColor(Color.TRANSPARENT)
            crayon.setBitmap(bitmap)
            if (border>0f) {
                ink.style=Paint.Style.STROKE
                ink.strokeWidth=2*border
                ink.color=Color.BLACK
                label.draw(crayon,border,baseline,ink)
            }
            ink.style=Paint.Style.FILL
            ink.strokeWidth=0f
            ink.color=line.color or Color.BLACK
            label.draw(crayon,border,baseline,ink)
        } catch (_: RuntimeException) {
            pool.release(bitmap)
            return null
        } catch (_: OutOfMemoryError) {
            pool.release(bitmap)
            return null
        } finally {
            crayon.setBitmap(null)
        }
        return bitmap
    }

    private fun enqueue(line: Line) {
        val start: Boolean
        synchronized(pending) {
            pending.addLast(line)
            start=!draining
            if (start) draining=true
        }
        if (start) mixer.post(drain)
    }

    private fun commit(line: Line,gen: Long,key: String?,bitmap: Bitmap) {
        if (!isAttachedToWindow || line.gen!=gen) {
            pool.release(bitmap)
            return
        }
        if (key!=null) {
            val known=shared[key]
            if (known!=null && known.bitmap!=null) {
                // Another row finished the same text first; adopt its pixels.
                pool.release(bitmap)
                known.refs++
                known.seen=SystemClock.uptimeMillis()
                line.shared=known
                line.bitmap=known.bitmap
            } else {
                val fresh=Shared(bitmap,1,SystemClock.uptimeMillis())
                shared[key]=fresh
                line.shared=fresh
                line.bitmap=bitmap
                sweepShared()
            }
        } else {
            line.bitmap=bitmap
        }
        wake()
    }

    /** Evicts the least recently shown idle entry once the table is full. */
    private fun sweepShared() {
        while (shared.size>SHARED_CAP) {
            var victim: String?=null
            var oldest=Long.MAX_VALUE
            for ((key,item) in shared) {
                if (item.refs>0) continue
                if (item.seen<oldest) { oldest=item.seen; victim=key }
            }
            val key=victim ?: return
            shared.remove(key)?.bitmap?.let { pool.release(it) }
        }
    }

    private fun lineKey(text: String,color: Int): String =
        "${ink.textSize}|${border}|${color and 0x00ffffff}|$text"

    fun receive(data: Map<*,*>) {
        if (data["clear"]==true) reset()
        if (!running || !isAttachedToWindow || width<1 || height<1) return
        val now=SystemClock.uptimeMillis()
        if (prune(now)) wake()
        val frame=(data["art"] as? Number)?.toLong()
        if (frame!=null) {
            // Plain mode never subscribes to pictures, so no frame is stored.
            if (!plain && art.accept(frame,data,now)) wake()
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
            wake()
        }
        val raw=data["text"] as? String ?: return
        if (raw.isBlank() || raw.length>1024) return
        val id=(data["number"] as? Number)?.toLong() ?: return
        val options=data["style"] as? Map<*,*> ?: return
        if (!ready || style==null) configure(options)
        if (rows<=0) return
        val color=((data["color"] as? Number)?.toInt() ?: Color.WHITE) and 0x00ffffff
        ink.style=Paint.Style.FILL
        val text=art.decorate(raw,data["slots"] as? List<*>,ink,plain)
        // Only a plain string can share pixels: a spanned row carries a
        // picture, and the same text cannot be reissued with it.
        val stamp=text as? String
        val key=if (stamp==null) null else lineKey(stamp,color)
        fun add(fixed: Boolean,lower: Boolean=false) {
            if (rows<=0) return
            val range=if (lower) rows-1 downTo 0 else 0 until rows
            // A fixed line occupies a whole row. All scrolling items in
            // this window advance at the same speed in display pixels.
            val row=range.firstOrNull { slot ->
                lines.none { other -> other.row==slot && (fixed || other.fixed ||
                    (now-other.start)*speed<other.span+8*density) }
            } ?: return
            // A crowded band merges repetitions instead of painting each one,
            // whether the pixels are shared or not.
            if (key!=null && lines.size*2>=maxLines) {
                val last=recent[key]
                if (last!=null && now-last<MERGE_MS) { drops++; return }
            }
            // A crowded band keeps the newest voice: retire the oldest
            // scrolling row instead of refusing the message.
            if (lines.size>=maxLines) {
                var victim=-1
                var oldest=Long.MAX_VALUE
                for (index in lines.indices) {
                    val other=lines[index]
                    if (other.fixed) continue
                    if (other.start<oldest) { oldest=other.start; victim=index }
                }
                if (victim<0) { drops++; return }
                releaseLine(lines.removeAt(victim))
                drops++
            }
            val room=if (fixed) width-2*border-4*density else width*4f
            if (room<=0) return
            val l0=System.nanoTime()
            val label=art.layout(text,ink,room) ?: return
            layoutNs+=System.nanoTime()-l0
            layoutCount++
            val span=label.width+2*border
            val life=if (fixed) holdMs else ((span+width)/speed).toLong()+1
            if (key!=null) {
                val known=shared[key]
                if (known!=null && known.bitmap!=null) {
                    known.refs++
                    known.seen=now
                    recent[key]=now
                    val line=obtainLine()
                    line.id=id
                    line.label=label
                    line.color=color
                    line.span=span
                    line.row=row
                    line.start=now
                    line.fixed=fixed
                    line.expires=now+life
                    line.key=key
                    line.shared=known
                    line.bitmap=known.bitmap
                    lines.add(line)
                    return
                }
            }
            if (key!=null) recent[key]=now
            if (recent.size>96) recent.clear()
            val line=obtainLine()
            line.id=id
            line.label=label
            line.color=color
            line.span=span
            line.row=row
            line.start=now
            line.fixed=fixed
            line.expires=now+life
            line.key=key
            line.shared=null
            line.bitmap=null
            lines.add(line)
            if (key==null) line.bitmap=bleachNow(line) else enqueue(line)
        }
        if (data["top"]==true) add(true)
        if (data["bottom"]==true) add(true,true)
        if (data["scroll"]==true) add(false)
        // The lane the message just took has to exist before it is drawn.
        grow()
        retainArt()
        // A fixed row may have queued its expiry several seconds ahead.
        // A new scrolling item must wake that sleeping canvas immediately.
        if (lines.isNotEmpty()) wake()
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

    /** Rolling two second readout, so the cost of a frame can be read from
     * logcat instead of guessed from a whole-process thread dump. */
    private fun report(now: Long) {
        if (reportAt==0L) { reportAt=now+2000L; return }
        if (now<reportAt) return
        val count=frames.coerceAtLeast(1)
        val lays=layoutCount.coerceAtLeast(1)
        Log.d(TAG,"fps=${count/2.0} draw=${spentNs/1e6/count}ms " +
            "prune=${pruneNs/1e6/count} adv=${advNs/1e6/count} blit=${blitNs/1e6/count} " +
            "layout=${layoutNs/1e6/lays}ms/x$layoutCount rows=${lines.size} " +
            "cap=$rows vis=$shown " +
            "hit=$hits miss=$misses drop=$drops shared=${shared.size} pool=${pool.held/1024}KB")
        frames=0
        hits=0
        misses=0
        drops=0
        spentNs=0
        pruneNs=0
        advNs=0
        blitNs=0
        layoutNs=0
        layoutCount=0
        reportAt=now+2000L
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (!running) return
        if (lines.isEmpty()) { settle(SystemClock.uptimeMillis()); return }
        val began=System.nanoTime()
        // A bitmap handed back this frame may still sit in the display list of
        // the frame before it; the pool only reissues it from the next one on.
        pool.advance()
        val now=SystemClock.uptimeMillis()
        sampleCadence(now)
        prune(now)
        val cut1=System.nanoTime()
        pruneNs+=cut1-began
        if (lines.isEmpty()) { settle(now); return }
        settle(now)
        val nextFrame=art.advance(now)
        val cut2=System.nanoTime()
        advNs+=cut2-cut1
        var delay=if (nextFrame==Long.MAX_VALUE) Long.MAX_VALUE else max(nextFrame,frameDelay)
        brush.alpha=alphaByte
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
            val bitmap=line.bitmap
            if (bitmap==null) { misses++; continue }
            canvas.drawBitmap(bitmap,x-border,line.row*pitch,brush)
            hits++
        }
        val cut3=System.nanoTime()
        blitNs+=cut3-cut2
        spentNs+=cut3-began
        frames++
        if (debugCost && (frames and 15L)==0L) {
            val text="draw=${spentNs/1e6/frames}ms hit+$hits rows=${lines.size} vis=$shown"
            brush.textSize=11*density
            val faded=brush.alpha
            brush.alpha=200
            canvas.drawText(text,8f,12*density,brush)
            brush.alpha=faded
        }
        report(now)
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

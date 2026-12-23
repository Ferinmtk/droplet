package dev.droplet.app

import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import kotlin.math.hypot
import kotlin.math.max

/**
 * The touchpad's gestures, as the web touchpad has them (static/remote.js):
 *
 * - one finger slides the pointer, with acceleration
 * - tap: left click; two-finger tap: right click; three-finger tap: middle
 * - double-tap: double click; double-tap and hold (or slide): drag
 * - two fingers sliding: scroll, in the natural direction (content follows the fingers)
 *
 * Distances are in dp, times from the events' own clock, so a phone with a
 * dense screen feels the same as one without.
 */
class TouchpadGestures(
    /** dp per screen pixel (1 / density). */
    private val dpPerPx: Float,
    private val sink: Sink,
    private val handler: Handler = Handler(Looper.getMainLooper()),
) {
    interface Sink {
        /** Moves the pointer by counts (already accelerated; fractions are the sink's to carry). */
        fun move(dx: Float, dy: Float)

        fun button(button: Int, down: Boolean)

        fun click(button: Int, times: Int)

        /** Wheel steps: [vertical] positive scrolls up, [horizontal] positive scrolls right (HID's convention). */
        fun scroll(vertical: Float, horizontal: Float)

        /** Something the user should feel or see. */
        fun feedback(what: Feedback) {}
    }

    enum class Feedback { TAP, RIGHT_CLICK, MIDDLE_CLICK, DRAG_START, DRAG_END, SCROLL_START }

    /** Pointer speed: 1 is normal. */
    var speed = 1f

    private enum class Mode { PENDING, MOVE, DRAG, MULTI, SCROLL }

    private class Pt(var x: Float, var y: Float, var t: Long)

    private class Gesture(val t0: Long) {
        var maxPts = 1
        var moved = 0f
        var mode = Mode.PENDING
        var heldX = 0f
        var heldY = 0f
        /** This touch came soon after a tap: a double click, or a drag if held or slid. */
        var second = false
    }

    private val pts = HashMap<Int, Pt>()
    private var g: Gesture? = null
    private var pendingTap = false

    // a lone tap waits a moment, as it may be the first half of a double-tap or of a drag
    private val tapTimer = Runnable {
        if (pendingTap) {
            pendingTap = false
            sink.click(HidReports.BUTTON_LEFT, 1)
        }
    }
    private val holdTimer = Runnable { startDrag() }

    val dragging: Boolean get() = g?.mode == Mode.DRAG

    fun onTouch(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> down(e)
            MotionEvent.ACTION_POINTER_DOWN -> pointerDown(e)
            MotionEvent.ACTION_MOVE -> move(e)
            MotionEvent.ACTION_POINTER_UP -> pts.remove(e.getPointerId(e.actionIndex))
            MotionEvent.ACTION_UP -> {
                // the last finger is up, whatever came before
                pts.clear()
                end(e.eventTime, cancelled = false)
            }
            MotionEvent.ACTION_CANCEL -> {
                pts.clear()
                end(e.eventTime, cancelled = true)
            }
        }
        return true
    }

    /** Stops whatever is going on (the pad went away, or the connection did): a drag lets go, a waiting tap is dropped. */
    fun cancel() {
        handler.removeCallbacks(tapTimer)
        handler.removeCallbacks(holdTimer)
        pendingTap = false
        if (g?.mode == Mode.DRAG) {
            sink.button(HidReports.BUTTON_LEFT, false)
            sink.feedback(Feedback.DRAG_END)
        }
        g = null
        pts.clear()
    }

    private fun down(e: MotionEvent) {
        pts.clear()
        pts[e.getPointerId(0)] = Pt(e.getX(0), e.getY(0), e.eventTime)
        handler.removeCallbacks(holdTimer)
        val gest = Gesture(e.eventTime)
        g = gest
        if (pendingTap) {
            handler.removeCallbacks(tapTimer)
            pendingTap = false
            gest.second = true
            handler.postDelayed(holdTimer, HOLD_MS)
        }
    }

    private fun pointerDown(e: MotionEvent) {
        val i = e.actionIndex
        pts[e.getPointerId(i)] = Pt(e.getX(i), e.getY(i), e.eventTime)
        val gest = g ?: return
        gest.maxPts = max(gest.maxPts, pts.size)
        if (gest.mode == Mode.DRAG) return
        handler.removeCallbacks(holdTimer)
        if (gest.second) {
            // the earlier tap still counts
            gest.second = false
            sink.click(HidReports.BUTTON_LEFT, 1)
        }
        gest.mode = Mode.MULTI
    }

    private fun move(e: MotionEvent) {
        val gest = g ?: return
        var sumX = 0f
        var sumY = 0f
        var n = 0
        var dt = 0L
        for (i in 0 until e.pointerCount) {
            val p = pts[e.getPointerId(i)] ?: continue
            val dx = (e.getX(i) - p.x) * dpPerPx
            val dy = (e.getY(i) - p.y) * dpPerPx
            dt = e.eventTime - p.t
            p.x = e.getX(i)
            p.y = e.getY(i)
            p.t = e.eventTime
            gest.moved += hypot(dx, dy)
            sumX += dx
            sumY += dy
            n++
        }
        if (n == 0) return

        if (gest.mode == Mode.MULTI || gest.mode == Mode.SCROLL) {
            if (gest.mode == Mode.MULTI && gest.moved > SLOP_DP * 2 && pts.size >= 2) {
                gest.mode = Mode.SCROLL
                sink.feedback(Feedback.SCROLL_START)
            }
            if (gest.mode != Mode.SCROLL || pts.size < 2) return
            // the fingers' average movement; natural: the content follows them
            val cx = sumX / n
            val cy = sumY / n
            sink.scroll(vertical = cy / SCROLL_STEP_DP, horizontal = -cx / SCROLL_STEP_DP)
            return
        }
        if (pts.size != 1) return

        val gain = Accel.gain(sumX, sumY, dt, speed)
        val ax = sumX * gain
        val ay = sumY * gain
        when (gest.mode) {
            Mode.PENDING -> {
                gest.heldX += ax
                gest.heldY += ay
                if (gest.moved <= SLOP_DP) return
                if (gest.second) startDrag() else gest.mode = Mode.MOVE
                // what moved inside the slop isn't lost
                sink.move(gest.heldX, gest.heldY)
            }
            Mode.MOVE, Mode.DRAG -> sink.move(ax, ay)
            else -> Unit
        }
    }

    private fun startDrag() {
        val gest = g ?: return
        if (gest.mode == Mode.DRAG) return
        handler.removeCallbacks(holdTimer)
        gest.mode = Mode.DRAG
        sink.button(HidReports.BUTTON_LEFT, true)
        sink.feedback(Feedback.DRAG_START)
    }

    private fun end(time: Long, cancelled: Boolean) {
        val gest = g ?: return
        g = null
        handler.removeCallbacks(holdTimer)
        if (gest.mode == Mode.DRAG) {
            sink.button(HidReports.BUTTON_LEFT, false)
            sink.feedback(Feedback.DRAG_END)
            return
        }
        if (cancelled) {
            if (gest.second) sink.click(HidReports.BUTTON_LEFT, 1)
            return
        }
        val tap = time - gest.t0 < TAP_MS && gest.moved < SLOP_DP * gest.maxPts
        if (tap && gest.maxPts == 1) {
            sink.feedback(Feedback.TAP)
            if (gest.second) {
                sink.click(HidReports.BUTTON_LEFT, 2)
                return
            }
            pendingTap = true
            handler.postDelayed(tapTimer, DOUBLE_MS)
            return
        }
        if (gest.second) sink.click(HidReports.BUTTON_LEFT, 1)
        if (tap && gest.mode == Mode.MULTI) {
            val right = gest.maxPts == 2
            sink.click(if (right) HidReports.BUTTON_RIGHT else HidReports.BUTTON_MIDDLE, 1)
            sink.feedback(if (right) Feedback.RIGHT_CLICK else Feedback.MIDDLE_CLICK)
        }
    }

    companion object {
        /** How far (dp) a finger may wander and still tap. */
        const val SLOP_DP = 7f
        /** The longest tap, ms. */
        const val TAP_MS = 260L
        /** A second touch this soon after a tap may become a double click or a drag. */
        const val DOUBLE_MS = 230L
        /** ...and holding it this long starts a drag. */
        const val HOLD_MS = 180L
        /** Finger travel (dp) per wheel step. */
        const val SCROLL_STEP_DP = 24f
    }
}

/**
 * The touchpad surface: every touch on it (and on its hint) goes to [gestures], and the
 * screen around it doesn't scroll or steal them.
 *
 * Under the touches it draws droplet's key field ([PadKeys]): black keys on a near black
 * pad that rise, grow, tilt and glow teal around the finger, lag a little like springs,
 * leave a short fading trail, and send a ring outward on a tap. That is only something to
 * see: what reaches the computer is [gestures]' alone, exactly as without it.
 */
class TouchpadView @JvmOverloads constructor(
    context: android.content.Context,
    attrs: android.util.AttributeSet? = null,
) : android.widget.FrameLayout(context, attrs) {
    var gestures: TouchpadGestures? = null

    private val keys = PadKeys(resources.displayMetrics.density)
    private val still = context.motionOff()
    private var downAt = 0L
    private var downX = 0f
    private var downY = 0f
    private var lastFrame = 0L

    init {
        setWillNotDraw(false)
        clipToOutline = true
    }

    override fun onInterceptTouchEvent(ev: MotionEvent): Boolean = gestures != null

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val g = gestures ?: return super.onTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_DOWN) parent?.requestDisallowInterceptTouchEvent(true)
        g.onTouch(event)
        light(event)
        if (event.actionMasked == MotionEvent.ACTION_UP) performClick()
        return true
    }

    /** Moves the glow with the first finger; a quick tap sends a ring out. */
    private fun light(e: MotionEvent) {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downAt = e.eventTime
                downX = e.x
                downY = e.y
                keys.touch(e.x, e.y, jump = true)
            }
            MotionEvent.ACTION_MOVE -> keys.touch(e.getX(0), e.getY(0), jump = false)
            MotionEvent.ACTION_UP -> {
                val d = hypot(e.x - downX, e.y - downY) / resources.displayMetrics.density
                if (!still && e.eventTime - downAt < TouchpadGestures.TAP_MS && d < TouchpadGestures.SLOP_DP) {
                    keys.wave(e.x, e.y, android.os.SystemClock.uptimeMillis())
                }
                keys.lift()
            }
            MotionEvent.ACTION_CANCEL -> keys.lift()
        }
        invalidate()
    }

    override fun onDraw(canvas: android.graphics.Canvas) {
        super.onDraw(canvas)
        val now = android.os.SystemClock.uptimeMillis()
        val dt = if (lastFrame == 0L) 0.016f else ((now - lastFrame) / 1000f).coerceIn(0f, 0.05f)
        lastFrame = now
        val moving = keys.draw(canvas, width, height, now, dt, still)
        if (moving) postInvalidateOnAnimation() else lastFrame = 0L
    }

    // accessibility: a tap on the pad is a click
    override fun performClick(): Boolean = super.performClick()
}

/**
 * The touchpad's key field, after the design's reference (tp_core.js, tpStep): a grid of
 * keys about 22dp square, 26.5dp apart. Each frame a key's level follows how close the
 * finger is (and the tap ring), and falls back slowly, which leaves the trail.
 */
class PadKeys(private val density: Float) {
    private var fx = 0f
    private var fy = 0f
    private var tx = 0f
    private var ty = 0f
    private var down = false
    private var waveX = 0f
    private var waveY = 0f
    private var waveAt = -1L
    private var lev = FloatArray(0)
    private var cols = 0
    private var rows = 0
    private var ox = 0f
    private var oy = 0f
    private var order = IntArray(0)

    private val keyPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val edgePaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val shadowPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val glowPaint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
    private val rect = android.graphics.RectF()
    private val camera = android.graphics.Camera()
    private val matrix = android.graphics.Matrix()

    fun touch(x: Float, y: Float, jump: Boolean) {
        tx = x
        ty = y
        if (jump || !down) {
            fx = x
            fy = y
        }
        down = true
    }

    fun lift() {
        down = false
    }

    fun wave(x: Float, y: Float, now: Long) {
        waveX = x
        waveY = y
        waveAt = now
    }

    private fun layout(w: Int, h: Int) {
        val pitch = PITCH * density
        val c = max(1, ((w - 2 * MARGIN * density + (pitch - KEY * density)) / pitch).toInt())
        val r = max(1, ((h - 2 * MARGIN * density + (pitch - KEY * density)) / pitch).toInt())
        if (c == cols && r == rows) return
        cols = c
        rows = r
        lev = FloatArray(c * r)
        order = IntArray(c * r)
        ox = (w - (c - 1) * pitch) / 2f
        oy = (h - (r - 1) * pitch) / 2f
    }

    /** Draws the keys; true while something is still moving (the caller asks for another frame). */
    fun draw(canvas: android.graphics.Canvas, w: Int, h: Int, now: Long, dt: Float, still: Boolean): Boolean {
        if (w == 0 || h == 0) return false
        layout(w, h)
        val pitch = PITCH * density
        val reach = REACH * density
        val pressReach = PRESS * density
        if (still) {
            fx = tx
            fy = ty
        } else {
            val k = kotlin.math.min(1f, dt * 10f)
            fx += (tx - fx) * k
            fy += (ty - fy) * k
        }
        var waveAge = if (waveAt >= 0) now - waveAt else -1L
        if (waveAge > WAVE_MS) {
            waveAt = -1L
            waveAge = -1L
        }
        var active = 0
        var moving = down && (kotlin.math.abs(tx - fx) > 0.5f || kotlin.math.abs(ty - fy) > 0.5f)
        for (i in lev.indices) {
            val cx = ox + (i % cols) * pitch
            val cy = oy + (i / cols) * pitch
            var e = 0f
            if (down) {
                val d = hypot(cx - fx, cy - fy)
                val k = max(0f, 1f - d / reach)
                e = k * k * (3 - 2 * k)
            }
            if (waveAge >= 0) {
                val rr = waveAge * 0.42f * density
                val wv = max(0f, 1f - kotlin.math.abs(hypot(cx - waveX, cy - waveY) - rr) / (24 * density)) * (1f - waveAge / WAVE_MS.toFloat())
                e = max(e, wv * 0.75f)
            }
            lev[i] = if (still) e else max(e, lev[i] - dt * 1.8f)
            if (lev[i] > 0.004f) {
                order[active++] = i
                if (lev[i] > e) moving = true
            }
        }
        if (waveAge >= 0) moving = true

        // the resting keys first, then the lit ones from dim to bright so the brightest sit on top
        for (i in lev.indices) if (lev[i] <= 0.004f) key(canvas, i, 0f, pitch, pressReach, still)
        sortByLevel(active)
        for (j in 0 until active) {
            val i = order[j]
            key(canvas, i, lev[i], pitch, pressReach, still)
        }
        return moving
    }

    private fun sortByLevel(n: Int) {
        for (a in 1 until n) {
            val v = order[a]
            var b = a - 1
            while (b >= 0 && lev[order[b]] > lev[v]) {
                order[b + 1] = order[b]
                b--
            }
            order[b + 1] = v
        }
    }

    private fun key(canvas: android.graphics.Canvas, i: Int, level: Float, pitch: Float, pressReach: Float, still: Boolean) {
        val cx = ox + (i % cols) * pitch
        val cy = oy + (i / cols) * pitch
        val dx = cx - fx
        val dy = cy - fy
        val d = hypot(dx, dy)
        val press = if (down && d < pressReach) 1f - d / pressReach else 0f
        val half = KEY * density / 2f
        val radius = 6f * density
        val lift = if (still) 0f else (level * 8f - press * 3f) * density
        val scale = if (still) 1f else 1f + level * 0.22f - press * 0.08f
        val m = level * 0.95f
        val r = (30 + (45 - 30) * m).toInt()
        val g = (30 + (212 - 30) * m).toInt()
        val b = (36 + (191 - 36) * m).toInt()
        val bump = (16 + 30 * level).toInt()

        canvas.save()
        canvas.translate(cx, cy - lift)
        if (level > 0.004f && !still) {
            val nx = (dx / (REACH * density)).coerceIn(-1f, 1f)
            val ny = (dy / (REACH * density)).coerceIn(-1f, 1f)
            camera.save()
            camera.rotateX(ny * level * 24f)
            camera.rotateY(nx * level * 24f)
            camera.getMatrix(matrix)
            camera.restore()
            canvas.concat(matrix)
        }
        canvas.scale(scale, scale)

        if (level > 0.02f) {
            // the teal glow around a lit key
            val gr = half + level * 22f * density
            glowPaint.shader = android.graphics.RadialGradient(0f, 0f, gr,
                intArrayOf(android.graphics.Color.argb((level * 0.6f * 255).toInt(), 45, 212, 191), android.graphics.Color.argb(0, 45, 212, 191)),
                floatArrayOf(0.45f, 1f), android.graphics.Shader.TileMode.CLAMP)
            canvas.drawCircle(0f, 0f, gr, glowPaint)
        }
        // its shadow, longer as it rises
        shadowPaint.color = android.graphics.Color.argb(140, 0, 0, 0)
        val drop = (1f + level * 6f) * density
        rect.set(-half, -half + drop, half, half + drop)
        canvas.drawRoundRect(rect, radius, radius, shadowPaint)
        // the key, a shade lighter at the top
        rect.set(-half, -half, half, half)
        keyPaint.shader = if (level <= 0.004f) restShader(half) else gradient(half, r, g, b, bump)
        canvas.drawRoundRect(rect, radius, radius, keyPaint)
        // the bottom edge, a little darker
        edgePaint.color = android.graphics.Color.argb(115, 0, 0, 0)
        rect.set(-half + radius * 0.6f, half - 2 * density, half - radius * 0.6f, half)
        canvas.drawRect(rect, edgePaint)
        // a faint highlight along the top edge
        edgePaint.color = android.graphics.Color.argb(((0.07f + 0.35f * level) * 255).toInt(), 255, 255, 255)
        rect.set(-half + radius * 0.6f, -half, half - radius * 0.6f, -half + density)
        canvas.drawRect(rect, edgePaint)
        canvas.restore()
    }

    private var rest: android.graphics.Shader? = null
    private var restHalf = 0f

    /** The resting keys all share one gradient. */
    private fun restShader(half: Float): android.graphics.Shader {
        rest?.takeIf { restHalf == half }?.let { return it }
        return gradient(half, 30, 30, 36, 16).also {
            rest = it
            restHalf = half
        }
    }

    private fun gradient(half: Float, r: Int, g: Int, b: Int, bump: Int) = android.graphics.LinearGradient(
        0f, -half, 0f, half,
        android.graphics.Color.rgb(kotlin.math.min(255, r + bump), kotlin.math.min(255, g + bump), kotlin.math.min(255, b + bump + 2)),
        android.graphics.Color.rgb(r, g, b),
        android.graphics.Shader.TileMode.CLAMP,
    )

    companion object {
        const val PITCH = 26.5f
        const val KEY = 22.5f
        const val MARGIN = 12f
        /** How far (dp) from the finger keys still light up. */
        const val REACH = 92f
        /** Keys this close (dp) to a finger that is down are pressed in. */
        const val PRESS = 34f
        const val WAVE_MS = 900L
    }
}

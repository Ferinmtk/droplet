package dev.droplet.app

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.util.AttributeSet
import android.view.View
import androidx.appcompat.widget.AppCompatTextView
import androidx.core.content.ContextCompat
import androidx.core.content.res.ResourcesCompat
import kotlin.math.min

/**
 * The pond on the pairing and find-a-TV screens: this phone as a drop in the middle, with
 * quiet rings around it. While it searches, ripples spread out from the drop; when it
 * stops (or the phone's Remove animations is on) the water is still.
 */
class PondView @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) : View(context, attrs) {
    /** Looking for devices: ripples spread. */
    var searching = false
        set(v) {
            if (v != field) {
                field = v
                started = 0L
                invalidate()
            }
        }

    /** The words under the drop, or none. */
    var label: String? = context.getString(R.string.pond_this_phone)
        set(v) {
            field = v
            invalidate()
        }

    private val still = context.motionOff()
    private val d = resources.displayMetrics.density
    private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.2f * d
        color = ContextCompat.getColor(context, R.color.border)
    }
    private val ripple = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2f * d
        color = ContextCompat.getColor(context, R.color.primary)
    }
    private val water = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ContextCompat.getColor(context, R.color.card) }
    private val edge = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * d
        color = ContextCompat.getColor(context, R.color.border)
    }
    private val words = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
        textSize = 12 * resources.displayMetrics.scaledDensity
        color = ContextCompat.getColor(context, R.color.accent)
        if (!isInEditMode) typeface = ResourcesCompat.getFont(context, R.font.plus_jakarta_sans_bold)
    }
    private val drop = ContextCompat.getDrawable(context, R.drawable.ic_drop_color)
    private var started = 0L

    override fun onDraw(canvas: Canvas) {
        val cx = width / 2f
        val cy = height / 2f
        val r = min(width, height) / 2f - 2 * d
        // the still rings
        for (k in listOf(1f, 0.72f, 0.46f)) canvas.drawCircle(cx, cy, r * k, ring)
        // ripples, while searching
        if (searching && !still) {
            val now = android.os.SystemClock.uptimeMillis()
            if (started == 0L) started = now
            for (i in 0 until 3) {
                val t = ((now - started + i * PERIOD / 3) % PERIOD) / PERIOD.toFloat()
                ripple.alpha = ((1f - t) * 0.55f * 255).toInt()
                canvas.drawCircle(cx, cy, r * (0.3f + 0.7f * t), ripple)
            }
            postInvalidateOnAnimation()
        }
        // this phone, a drop in the middle
        val inner = r * 0.3f
        canvas.drawCircle(cx, cy, inner, water)
        canvas.drawCircle(cx, cy, inner, edge)
        val s = (inner * 0.62f).toInt()
        val lift = if (label != null) inner * 0.18f else 0f
        drop?.setBounds((cx - s / 2).toInt(), (cy - s / 2 - lift).toInt(), (cx + s / 2).toInt(), (cy + s / 2 - lift).toInt())
        drop?.draw(canvas)
        label?.let { canvas.drawText(it, cx, cy + inner * 0.62f, words) }
    }

    companion object {
        const val PERIOD = 2400L
    }
}

/**
 * The pairing code, one digit to a pebble. It is a TextView (its text is the code, which is
 * what screen readers and the tests read); only the drawing differs.
 */
class PebbleCodeView @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) :
    AppCompatTextView(context, attrs) {
    private val d = resources.displayMetrics.density
    private val cell = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ContextCompat.getColor(context, R.color.card) }
    private val cellEdge = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * d
        color = ContextCompat.getColor(context, R.color.border)
    }
    private val path = android.graphics.Path()
    private val rect = android.graphics.RectF()

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        setMeasuredDimension(w, (CELL_H * d).toInt() + paddingTop + paddingBottom)
    }

    override fun onDraw(canvas: Canvas) {
        val code = text?.toString().orEmpty()
        if (code.isEmpty()) return
        val n = code.length
        val gap = 12 * d
        val cw = min(CELL_W * d, (width - paddingLeft - paddingRight - gap * (n - 1)) / n)
        val ch = CELL_H * d
        var x = (width - (cw * n + gap * (n - 1))) / 2f
        val top = paddingTop.toFloat()
        val p = paint
        p.color = currentTextColor
        p.textAlign = Paint.Align.CENTER
        val fm = p.fontMetrics
        for (c in code) {
            rect.set(x, top, x + cw, top + ch)
            path.reset()
            path.addRoundRect(rect, PebbleDrawable.radii(cw, ch), android.graphics.Path.Direction.CW)
            canvas.drawPath(path, cell)
            canvas.drawPath(path, cellEdge)
            canvas.drawText(c.toString(), x + cw / 2f, top + ch / 2f - (fm.ascent + fm.descent) / 2f, p)
            x += cw + gap
        }
    }

    companion object {
        const val CELL_W = 62f
        const val CELL_H = 76f
    }
}

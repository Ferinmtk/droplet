package dev.droplet.app

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.util.AttributeSet
import android.view.View
import androidx.core.content.ContextCompat
import kotlin.math.PI
import kotlin.math.sin

/**
 * A file's pebble that fills with water to the transfer's real percentage. The surface
 * sloshes only while bytes are moving, and keeps still when the phone's Remove animations
 * is on.
 */
class WaterPebble @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) : View(context, attrs) {
    /** How full, 0 to 1. */
    var level = 0f
        set(v) {
            val c = v.coerceIn(0f, 1f)
            if (c != field) {
                field = c
                invalidate()
            }
        }

    /** Bytes are moving: the surface sloshes. */
    var moving = false
        set(v) {
            if (v != field) {
                field = v
                invalidate()
            }
        }

    private val still = context.motionOff()
    private val back = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ContextCompat.getColor(context, R.color.pebble_file) }
    private val water = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ContextCompat.getColor(context, R.color.primary); alpha = 110 }
    private val shape = Path()
    private val wave = Path()
    private val rect = RectF()
    private var phase = 0f
    private var last = 0L

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        shape.reset()
        rect.set(0f, 0f, w.toFloat(), h.toFloat())
        shape.addRoundRect(rect, PebbleDrawable.radii(w.toFloat(), h.toFloat()), Path.Direction.CW)
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        canvas.drawPath(shape, back)
        if (level <= 0f) return
        val slosh = moving && !still
        if (slosh) {
            val now = android.os.SystemClock.uptimeMillis()
            if (last != 0L) phase += (now - last) / 900f * 2f * PI.toFloat()
            last = now
        } else last = 0L
        val top = h * (1f - level)
        val amp = if (slosh) h * 0.05f else 0f
        wave.reset()
        wave.moveTo(0f, h)
        var x = 0f
        val step = w / 12f
        while (x <= w + 0.5f) {
            wave.lineTo(x, top + amp * sin(phase + x / w * 2f * PI.toFloat()))
            x += step
        }
        wave.lineTo(w, h)
        wave.close()
        canvas.save()
        canvas.clipPath(shape)
        canvas.drawPath(wave, water)
        canvas.restore()
        if (slosh) postInvalidateOnAnimation()
    }
}

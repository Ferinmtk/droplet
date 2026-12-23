package dev.droplet.app

import android.content.res.ColorStateList
import android.content.res.Resources
import android.graphics.Canvas
import android.graphics.ColorFilter
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.drawable.Drawable
import android.util.AttributeSet
import org.xmlpull.v1.XmlPullParser

/**
 * droplet's pebble: a rounded square that sits a little heavier at the bottom, the CSS
 * `border-radius: 46% 54% 50% 50% / 60% 60% 40% 40%`. Icon tiles, action buttons and the
 * pairing code's digits use it.
 *
 * In XML: `<drawable class="dev.droplet.app.PebbleDrawable" android:color="@color/pebble" />`,
 * with `android:strokeColor` and `android:width` (the edge's width) for an edge.
 */
class PebbleDrawable private constructor(private val state: State) : Drawable() {
    constructor() : this(State())

    private class State : ConstantState() {
        var fill: ColorStateList? = null
        var stroke: ColorStateList? = null
        var strokeWidth = 0f

        override fun newDrawable(): Drawable = PebbleDrawable(this)
        override fun getChangingConfigurations(): Int = 0
    }

    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val path = Path()
    private val rect = RectF()

    override fun inflate(r: Resources, parser: XmlPullParser, attrs: AttributeSet, theme: Resources.Theme?) {
        super.inflate(r, parser, attrs, theme)
        // sorted by attribute id, as obtainAttributes wants
        val ids = intArrayOf(android.R.attr.color, android.R.attr.width, android.R.attr.strokeColor).sortedArray()
        val a = if (theme != null) theme.obtainStyledAttributes(attrs, ids, 0, 0) else r.obtainAttributes(attrs, ids)
        try {
            state.fill = a.getColorStateList(ids.indexOf(android.R.attr.color))
            state.stroke = a.getColorStateList(ids.indexOf(android.R.attr.strokeColor))
            state.strokeWidth = a.getDimension(ids.indexOf(android.R.attr.width), 0f)
        } finally {
            a.recycle()
        }
    }

    override fun getConstantState(): ConstantState = state

    override fun onBoundsChange(bounds: Rect) {
        val inset = state.strokeWidth / 2f
        rect.set(bounds.left + inset, bounds.top + inset, bounds.right - inset, bounds.bottom - inset)
        path.reset()
        path.addRoundRect(rect, radii(rect.width(), rect.height()), Path.Direction.CW)
    }

    override fun draw(canvas: Canvas) {
        state.fill?.let {
            fillPaint.color = it.getColorForState(getState(), it.defaultColor)
            canvas.drawPath(path, fillPaint)
        }
        val s = state.stroke
        if (s != null && state.strokeWidth > 0f) {
            strokePaint.strokeWidth = state.strokeWidth
            strokePaint.color = s.getColorForState(getState(), s.defaultColor)
            canvas.drawPath(path, strokePaint)
        }
    }

    override fun getOutline(outline: android.graphics.Outline) {
        if (android.os.Build.VERSION.SDK_INT >= 30) outline.setPath(path) else outline.setRoundRect(bounds, bounds.width() * 0.48f)
    }

    override fun setAlpha(alpha: Int) {
        fillPaint.alpha = alpha
        strokePaint.alpha = alpha
    }

    override fun setColorFilter(colorFilter: ColorFilter?) {
        fillPaint.colorFilter = colorFilter
        strokePaint.colorFilter = colorFilter
    }

    @Deprecated("Deprecated in Java")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT

    companion object {
        /** The corner radii (x, y per corner: top left, top right, bottom right, bottom left) for a w by h pebble. */
        fun radii(w: Float, h: Float) = floatArrayOf(
            0.46f * w, 0.60f * h,
            0.54f * w, 0.60f * h,
            0.50f * w, 0.40f * h,
            0.50f * w, 0.40f * h,
        )
    }
}

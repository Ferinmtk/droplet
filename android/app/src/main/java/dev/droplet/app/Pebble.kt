package dev.droplet.app

import android.graphics.Rect
import android.graphics.drawable.GradientDrawable

/**
 * droplet's pebble: a rounded square that sits a little heavier at the bottom, the CSS
 * `border-radius: 46% 54% 50% 50% / 60% 60% 40% 40%`. Icon tiles, action buttons and the
 * pairing code's digits use it.
 *
 * It is a [GradientDrawable] whose corners follow its size, so XML can use it like a
 * `<shape>`: `<drawable class="dev.droplet.app.PebbleDrawable"><solid .../></drawable>`.
 */
class PebbleDrawable : GradientDrawable() {
    override fun onBoundsChange(r: Rect) {
        super.onBoundsChange(r)
        cornerRadii = radii(r.width().toFloat(), r.height().toFloat())
    }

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

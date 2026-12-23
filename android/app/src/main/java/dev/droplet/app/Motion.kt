package dev.droplet.app

import android.animation.Animator
import android.animation.ObjectAnimator
import android.animation.PropertyValuesHolder
import android.animation.ValueAnimator
import android.view.View
import android.view.animation.PathInterpolator

/**
 * droplet's few movements (docs: the design's motion notes): taps answer within about
 * 120 ms, things come in on an easing that settles, the connected dot breathes slowly and
 * "Dropped in" pops once. None of it runs when the phone's Remove animations is on, and a
 * looping one stops when its view leaves the screen.
 */
object Motion {
    /** Things entering: fast, then settling (cubic-bezier(0.05, 0.7, 0.1, 1)). */
    val enter = PathInterpolator(0.05f, 0.7f, 0.1f, 1f)

    /** The connected dot: a slow swell, every 3 seconds. */
    fun breathe(dot: View) {
        if (dot.context.motionOff()) return
        loop(dot, ObjectAnimator.ofPropertyValuesHolder(dot,
            PropertyValuesHolder.ofFloat(View.SCALE_X, 1f, 1.35f, 1f),
            PropertyValuesHolder.ofFloat(View.SCALE_Y, 1f, 1.35f, 1f),
            PropertyValuesHolder.ofFloat(View.ALPHA, 1f, 0.7f, 1f)).apply { duration = 3000 })
    }

    /** Someone nearby, waiting to be tapped: a gentle bob (3.4 s). */
    fun bob(v: View, delayMs: Long = 0) {
        if (v.context.motionOff()) return
        val lift = -4f * v.resources.displayMetrics.density
        loop(v, ObjectAnimator.ofFloat(v, View.TRANSLATION_Y, 0f, lift, 0f).apply {
            duration = 3400
            startDelay = delayMs
        })
    }

    /** Arriving once ("Dropped in"): from small to a touch too big to its size. */
    fun pop(v: View) {
        if (v.context.motionOff()) return
        v.scaleX = 0.6f
        v.scaleY = 0.6f
        v.alpha = 0f
        v.animate().scaleX(1f).scaleY(1f).alpha(1f).setDuration(320)
            .setInterpolator(android.view.animation.OvershootInterpolator(2.2f)).start()
    }

    private fun loop(v: View, a: ValueAnimator) {
        a.repeatCount = ValueAnimator.INFINITE
        a.interpolator = android.view.animation.AccelerateDecelerateInterpolator()
        (v.getTag(R.id.motion_loop) as? Animator)?.cancel()
        v.setTag(R.id.motion_loop, a)
        val stop = object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(view: View) {
                if (!a.isStarted) a.start()
            }

            override fun onViewDetachedFromWindow(view: View) {
                a.cancel()
            }
        }
        v.addOnAttachStateChangeListener(stop)
        if (v.isAttachedToWindow) a.start()
    }
}

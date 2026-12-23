package dev.droplet.app

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.text.format.DateUtils
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import dev.droplet.app.databinding.ActivityChatBinding
import dev.droplet.app.mesh.Links
import dev.droplet.app.mesh.Outbox
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Messages with one device, sent directly (docs/mesh.md §6): what arrived
 * and what went, plus anything still waiting in the outbox. A message to a
 * device that's away goes through the hub, or waits here until it's back.
 */
class ChatActivity : AppCompatActivity() {
    private lateinit var b: ActivityChatBinding
    private lateinit var fp: String

    override fun onCreate(savedInstanceState: Bundle?) {
        edgeToEdge()
        super.onCreate(savedInstanceState)
        fp = intent.getStringExtra(EXTRA_FP) ?: run { finish(); return }
        b = ActivityChatBinding.inflate(layoutInflater)
        setContentView(b.root)
        b.root.padForSystemBars()
        b.toolbar.setNavigationOnClickListener { finish() }
        b.send.setOnClickListener { send() }
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                Mesh.changes.collect { render() }
            }
        }
    }

    override fun onStart() {
        super.onStart()
        Mesh.hold(TAG)
        showing = fp
        NotificationManagerCompat.from(this).cancel("chat-${fp.take(16)}", 0)
    }

    override fun onStop() {
        if (showing == fp) showing = null
        Mesh.release(TAG)
        super.onStop()
    }

    private fun render() {
        val n = Mesh.node
        val peer = n?.trust?.get(fp)
        b.toolbar.title = peer?.label ?: getString(R.string.mesh_act_text)
        // a nickname here: its own name too, small
        b.route.text = peer?.let { p ->
            Mesh.describeRoute(this, n.route(p)) + (p.nickname.takeIf { it.isNotEmpty() }?.let { " · " + p.name } ?: "")
        } ?: ""
        b.send.isEnabled = peer != null
        val msgs = n?.chat?.recent(fp).orEmpty()
        val waiting = n?.outbox?.forPeer(fp).orEmpty().filter { it.optString("kind") == "text" }
        b.messages.removeAllViews()
        if (msgs.isEmpty() && waiting.isEmpty()) {
            b.messages.addView(bubble(getString(R.string.mesh_chat_empty, peer?.label ?: "?"), null, mine = false, dim = true))
        }
        for (m in msgs) {
            val mine = m.optString("dir") == "out"
            val body = m.optString("body")
            // a link, or a message that's nothing but one: an Open button (never opened by itself here)
            val url = if (m.optString("kind") == "link") Links.checkUrlOrNull(body) else Links.onlyUrl(body)
            val meta = DateUtils.getRelativeTimeSpanString((m.optDouble("ts") * 1000).toLong()).toString() +
                (m.optString("route").takeIf { mine && it.isNotEmpty() && it != "null" }?.let { " · " + Mesh.describeRoute(this, it) } ?: "") +
                (if (m.optBoolean("opened")) " · " + getString(R.string.link_was_opened) else "")
            b.messages.addView(bubble(body, meta, mine, url = url))
        }
        for (j in waiting) {
            val meta = when (j.optString("state")) {
                Outbox.SENDING -> getString(R.string.mesh_chat_sending)
                else -> getString(R.string.mesh_chat_waiting, j.optString("error").takeIf { it != "null" }.orEmpty())
            }
            b.messages.addView(bubble(j.optString("body"), meta, mine = true, dim = true))
        }
        b.scroll.post { b.scroll.fullScroll(android.view.View.FOCUS_DOWN) }
    }

    private fun bubble(text: String, meta: String?, mine: Boolean, dim: Boolean = false, url: String? = null): LinearLayout {
        val pad = (10 * resources.displayMetrics.density).toInt()
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = if (mine) Gravity.END else Gravity.START
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT)
                .apply { bottomMargin = pad / 2 }
        }
        box.addView(TextView(this).apply {
            this.text = text
            // wrapped to its text, at most 80 % of the width, on its own side
            maxWidth = resources.displayMetrics.widthPixels * 4 / 5
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
            setTextIsSelectable(true)
            setPadding(pad * 7 / 5, pad, pad * 7 / 5, pad)
            setBackgroundResource(if (mine) R.drawable.bubble_mine else R.drawable.bubble_theirs)
            // white on the purple, always; a message still waiting is a little faded
            setTextColor(ContextCompat.getColor(this@ChatActivity, when {
                mine -> R.color.on_primary
                dim -> R.color.dim
                else -> R.color.text
            }))
            if (mine && dim) alpha = 0.7f
            textSize = 15f
        })
        if (url != null) box.addView(com.google.android.material.button.MaterialButton(this,
            null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
            id = R.id.open_link
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
            setText(R.string.link_open)
            setOnClickListener {
                if (!Mesh.openUrl(this@ChatActivity, url)) {
                    Toast.makeText(this@ChatActivity, R.string.no_app_for_link, Toast.LENGTH_LONG).show()
                }
            }
        })
        if (meta != null) box.addView(TextView(this).apply {
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
            this.text = meta
            textSize = 12f
            setPadding(pad / 2, pad / 3, pad / 2, 0)
            setTextColor(ContextCompat.getColor(this@ChatActivity, R.color.dim))
        })
        return box
    }

    private fun send() {
        val text = b.input.text.toString().trim()
        if (text.isEmpty()) return
        lifecycleScope.launch {
            val r = withContext(Dispatchers.IO) { runCatching { Mesh.node?.sendText(fp, text) ?: error(getString(R.string.mesh_off_now)) } }
            r.onSuccess { b.input.text.clear() }
                .onFailure { Toast.makeText(this@ChatActivity, getString(R.string.mesh_failed, it.message), Toast.LENGTH_LONG).show() }
            render()
        }
    }

    companion object {
        private const val EXTRA_FP = "fp"
        private const val TAG = "chat"

        /** The peer whose chat is on screen: its messages don't notify. */
        @Volatile var showing: String? = null

        fun intent(context: Context, fp: String): Intent =
            Intent(context, ChatActivity::class.java).putExtra(EXTRA_FP, fp)
    }
}

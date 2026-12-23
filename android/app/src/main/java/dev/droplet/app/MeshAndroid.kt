package dev.droplet.app

import android.content.ContentValues
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import dev.droplet.app.mesh.MeshFiles
import dev.droplet.app.mesh.Seen
import dev.droplet.app.mesh.PeerDirectory
import dev.droplet.app.mesh.TrustList
import java.io.File

/**
 * mDNS for the mesh (docs/mesh.md §2) with Android's NsdManager: announces
 * `_droplet-peer._tcp` on the mesh port with the TXT records, and browses
 * for other peers with the same code that finds hubs ([Discovery]).
 * An announcement is only a hint: the connection is checked by fingerprint.
 *
 * Announcing can fail (NsdManager says so in a callback, or throws): each
 * failure is logged, a short TXT set ([minimalTxt]) is tried once, and then
 * the whole thing again after 2 s, 5 s, 15 s and every minute after that.
 * A new Wi-Fi (or new addresses on it) announces again.
 */
class NsdPeerDirectory(context: Context) : PeerDirectory {
    private val app = context.applicationContext
    private val nsd: NsdManager? = runCatching { app.getSystemService(NsdManager::class.java) }.getOrNull()
    private val main = Handler(Looper.getMainLooper())
    private var registration: NsdManager.RegistrationListener? = null
    private var browsing: Discovery.Handle? = null
    @Volatile private var seen: List<Seen> = emptyList()
    private var port = 0
    private var ownFp = ""
    private var txt: Map<String, String> = emptyMap()
    /** Bumped on each attempt: callbacks from an older one are ignored. */
    private var generation = 0
    /** Failed rounds in a row, for the back-off. */
    private var failures = 0
    private var closed = false
    private var netCallback: ConnectivityManager.NetworkCallback? = null
    /** Each Wi-Fi or Ethernet network's addresses, to tell when they change. */
    private val networks = HashMap<Network, Set<String>>()
    private var lastAddresses: Set<String> = emptySet()

    override fun start(port: Int, txt: Map<String, String>, onSeen: (Seen) -> Unit) {
        synchronized(this) {
            this.port = port
            this.txt = txt
            ownFp = txt["fp"].orEmpty()
            closed = false
        }
        register(minimal = false)
        watchNetworks()
        browsing = Discovery.browseType(app, SERVICE_TYPE, ::parse, onChange = { list ->
            val others = list.filter { it.fp != ownFp }
            val before = seen
            seen = others
            others.filter { it !in before }.forEach(onSeen)
        })
    }

    @Synchronized
    private fun register(minimal: Boolean) {
        val n = nsd ?: return
        if (closed) return
        main.removeCallbacks(retry)
        val g = ++generation
        val p = port
        val records = if (minimal) minimalTxt(txt) else txt
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {
                synchronized(this@NsdPeerDirectory) { if (g == generation) failures = 0 }
                Log.i(TAG, "mdns: announced as \"${info.serviceName}\" on port $p" + if (minimal) " with the short TXT set" else "")
            }
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "mdns: announcing failed with error $errorCode (${errorName(errorCode)})" + if (minimal) " with the short TXT set" else "")
                failed(g, minimal, this)
            }
            override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "mdns: taking the announcement down failed with error $errorCode")
            }
        }
        try {
            val info = serviceInfo(records, p) { k, e -> Log.w(TAG, "mdns: left the TXT record \"$k\" out: ${e.message}") }
            registration = listener
            n.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            Log.w(TAG, "mdns: couldn't announce on port $p" + (if (minimal) " with the short TXT set" else ""), e)
            failed(g, minimal, listener)
        }
    }

    /** One attempt failed: the short TXT set next, or the next round after a wait. */
    private fun failed(g: Int, minimal: Boolean, listener: NsdManager.RegistrationListener) {
        synchronized(this) {
            if (g != generation || closed) return
            if (registration === listener) registration = null
            if (!minimal) {
                main.post { register(minimal = true) }
                return
            }
            val wait = retryDelay(failures)
            failures++
            Log.i(TAG, "mdns: trying to announce again in ${wait / 1000} s")
            main.postDelayed(retry, wait)
        }
    }

    private val retry = Runnable { register(minimal = false) }

    @Synchronized
    private fun unregister() {
        generation++
        main.removeCallbacks(retry)
        registration?.let { l -> runCatching { nsd?.unregisterService(l) } }
        registration = null
    }

    override fun update(txt: Map<String, String>) {
        synchronized(this) {
            this.txt = txt
            failures = 0
        }
        unregister()
        register(minimal = false)
    }

    // --- the network changing ----------------------------------------------------------------

    /** Announces again once a Wi-Fi or Ethernet network comes or goes, or its addresses change. */
    private fun watchNetworks() {
        val cm = runCatching { app.getSystemService(ConnectivityManager::class.java) }.getOrNull() ?: return
        synchronized(this) { lastAddresses = currentAddresses(cm) }
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) {
                val addrs = lp.linkAddresses.map { it.address.hostAddress.orEmpty() }.toSet()
                synchronized(this@NsdPeerDirectory) { networks[network] = addrs }
                changed()
            }
            override fun onLost(network: Network) {
                synchronized(this@NsdPeerDirectory) { networks.remove(network) }
                changed()
            }
        }
        val req = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
            .build()
        runCatching { cm.registerNetworkCallback(req, cb) }.onSuccess { netCallback = cb }
    }

    private fun currentAddresses(cm: ConnectivityManager): Set<String> = runCatching {
        @Suppress("DEPRECATION")
        cm.allNetworks.filter { net ->
            val nc = cm.getNetworkCapabilities(net) ?: return@filter false
            nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || nc.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        }.flatMap { net -> cm.getLinkProperties(net)?.linkAddresses.orEmpty().map { it.address.hostAddress.orEmpty() } }.toSet()
    }.getOrDefault(emptySet())

    private fun changed() {
        synchronized(this) {
            val now = networks.values.flatten().toSet()
            if (closed || now == lastAddresses) return
            lastAddresses = now
            if (now.isEmpty()) return   // off the Wi-Fi: announce when the next one comes
        }
        // a switch is often lost, then available: wait for it to settle
        main.removeCallbacks(reannounce)
        main.postDelayed(reannounce, SETTLE_MS)
    }

    private val reannounce = Runnable {
        if (closed) return@Runnable
        Log.i(TAG, "mdns: the network changed, announcing again")
        synchronized(this) { failures = 0 }
        unregister()
        register(minimal = false)
    }

    override fun peers(): List<Seen> = seen

    override fun close() {
        synchronized(this) { closed = true }
        main.removeCallbacks(reannounce)
        netCallback?.let { cb -> runCatching { app.getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb) } }
        netCallback = null
        browsing?.stop()
        browsing = null
        unregister()
    }

    companion object {
        const val SERVICE_TYPE = "_droplet-peer._tcp"
        private const val TAG = "droplet-mesh"
        private const val SETTLE_MS = 1_500L
        /** Waits between failed rounds: 2 s, 5 s, 15 s, then every minute. */
        val RETRY_MS = listOf(2_000L, 5_000L, 15_000L, 60_000L)
        /** The TXT records a peer needs to be found and listed ([parse]): tried when the full set won't announce. */
        val MINIMAL_KEYS = listOf("id", "fp", "v", "name", "os")
        private val OSES = setOf("android", "windows", "linux")

        fun retryDelay(failures: Int): Long = RETRY_MS[failures.coerceIn(0, RETRY_MS.size - 1)]

        /** The short TXT set: only [MINIMAL_KEYS], in that order. */
        fun minimalTxt(txt: Map<String, String>): Map<String, String> {
            val out = LinkedHashMap<String, String>()
            for (k in MINIMAL_KEYS) txt[k]?.let { out[k] = it }
            return out
        }

        /** "<name> <first 6 of the id>", with only letters, digits, spaces and dashes. */
        fun serviceName(txt: Map<String, String>): String {
            val label = (txt["name"] ?: "droplet").replace(Regex("[^\\w\\- ]"), "").take(40).trim().ifEmpty { "droplet" }
            return "$label ${txt["id"].orEmpty().take(6)}".trim()
        }

        /**
         * What NsdManager announces. Built without `apply`: in there `port`
         * is NsdServiceInfo's own (0), which is how the port went missing
         * before and NsdManager threw "Invalid port number". A record it
         * won't take (too long) is left out ([skipped]) rather than the whole
         * announcement.
         */
        fun serviceInfo(txt: Map<String, String>, port: Int, skipped: (String, IllegalArgumentException) -> Unit = { _, _ -> }): NsdServiceInfo {
            val info = NsdServiceInfo()
            info.serviceName = serviceName(txt)
            info.serviceType = SERVICE_TYPE
            info.port = port
            for ((k, v) in txt) {
                try {
                    info.setAttribute(k, v)
                } catch (e: IllegalArgumentException) {
                    skipped(k, e)
                }
            }
            return info
        }

        private fun errorName(code: Int): String = when (code) {
            NsdManager.FAILURE_INTERNAL_ERROR -> "internal error"
            NsdManager.FAILURE_ALREADY_ACTIVE -> "already active"
            NsdManager.FAILURE_MAX_LIMIT -> "too many requests"
            else -> "unknown"
        }

        /** TXT records → a peer, or null if it isn't a usable one. */
        fun parse(host: String?, port: Int, attrs: Map<String, ByteArray?>): Seen? {
            fun txt(key: String): String? = attrs.entries.firstOrNull { it.key.equals(key, ignoreCase = true) }
                ?.value?.toString(Charsets.UTF_8)?.trim()
            val id = txt("id")?.lowercase() ?: return null
            val fp = txt("fp")?.replace(":", "")?.lowercase() ?: return null
            val v = txt("v") ?: return null
            if (!TrustList.PEER_ID.matches(id) || !TrustList.FINGERPRINT.matches(fp) || v.isEmpty() || !v.all { it.isDigit() }) return null
            if (host.isNullOrBlank() || port !in 1..65535) return null
            val os = txt("os")?.lowercase().orEmpty()
            val hub = txt("hub")?.lowercase().orEmpty()
            return Seen(fp = fp, id = id, name = TrustList.cleanName(txt("name"), id), os = if (os in OSES) os else "",
                caps = TrustList.cleanCaps(txt("caps").orEmpty().split(',')), hub = if (TrustList.PEER_ID.matches(hub)) hub else "",
                port = port, addresses = listOf(host))
        }
    }
}

/** Received files go to Downloads/droplet, where the Files app and other apps see them. */
object MeshDownloads {
    const val FOLDER = "droplet"

    fun save(context: Context, part: File, name: String, mime: String): Mesh.Saved {
        if (Build.VERSION.SDK_INT >= 29) return saveMediaStore(context, part, name, mime)
        // Android 8/9: the public folder if storage may be written, else the app's own Downloads
        val public = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), FOLDER)
        val dir = if ((public.isDirectory || public.mkdirs()) && public.canWrite()) public
            else File(context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), FOLDER).apply { mkdirs() }
        val dest = unique(name) { !File(dir, it).exists() }.let { File(dir, it) }
        part.inputStream().use { i -> dest.outputStream().use { i.copyTo(it) } }
        return Mesh.Saved(android.net.Uri.fromFile(dest), dest.path)
    }

    /** "photo.jpg", then "photo (1).jpg", … until [free] says yes. */
    fun unique(name: String, free: (String) -> Boolean): String {
        val safe = MeshFiles.safeName(name)
        if (free(safe)) return safe
        val dot = safe.lastIndexOf('.')
        val (stem, ext) = if (dot > 0) safe.substring(0, dot) to safe.substring(dot) else safe to ""
        var i = 1
        while (true) {
            val n = "$stem ($i)$ext"
            if (free(n)) return n
            i++
        }
    }

    @androidx.annotation.RequiresApi(29)
    private fun saveMediaStore(context: Context, part: File, name: String, mime: String): Mesh.Saved {
        val cr = context.contentResolver
        val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val rel = "${Environment.DIRECTORY_DOWNLOADS}/$FOLDER/"
        // never overwrite: pick a name no item in the folder has
        val taken = HashSet<String>()
        cr.query(collection, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), "${MediaStore.MediaColumns.RELATIVE_PATH}=?",
            arrayOf(rel), null)?.use { c -> while (c.moveToNext()) c.getString(0)?.let { taken.add(it) } }
        val finalName = unique(name) { it !in taken }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, finalName)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, rel)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = cr.insert(collection, values) ?: throw java.io.IOException("Downloads isn't available")
        try {
            cr.openOutputStream(uri, "w")?.use { out -> part.inputStream().use { it.copyTo(out) } }
                ?: throw java.io.IOException("can't write to Downloads")
            cr.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            runCatching { cr.delete(uri, null, null) }
            throw e
        }
        // MediaStore may still have renamed it; say what it's called now
        val shown = cr.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        } ?: finalName
        return Mesh.Saved(uri, "Download/$FOLDER/$shown")
    }
}

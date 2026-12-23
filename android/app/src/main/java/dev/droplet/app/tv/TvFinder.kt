package dev.droplet.app.tv

import android.content.Context
import android.net.ConnectivityManager
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import dev.droplet.app.Discovery
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.Socket

/**
 * "Find my TV": everything the phone can do to spot the Android / Google TVs
 * on the Wi-Fi while that screen is open, the way Google's own remote does.
 *
 * - It browses mDNS for the remote service (`_androidtvremote2._tcp`) and
 *   for Cast (`_googlecast._tcp`, which TVs announce more reliably), and
 *   starts both browses again every few seconds, so the phone keeps asking
 *   instead of waiting for a TV to speak up.
 * - It holds a Wi-Fi multicast lock while open: some phones (MIUI among
 *   them) drop multicast to save power, and with it the TVs' answers.
 * - If nothing has turned up after a few seconds, it tries the remote port
 *   on every address of the phone's own /24, which finds a TV even when
 *   mDNS doesn't get through at all.
 *
 * A Cast or scan find is listed only once its remote port (6466) answers,
 * so speakers and other Cast devices stay out of the list.
 */
internal class TvFinder(context: Context, private val onChange: (List<Tv.Found>) -> Unit) : Discovery.Handle {
    private val app = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val lock = Any()
    @Volatile private var stopped = false

    /** Seen through the remote service, by service name (the best source: it has the TV's name and Bluetooth address). */
    private val remote = LinkedHashMap<String, Tv.Found>()
    /** Seen through Cast or the scan and checked, by address. */
    private val extra = LinkedHashMap<String, Tv.Found>()
    /** Addresses already being checked or checked. */
    private val probed = HashSet<String>()

    private var browses: List<Discovery.Handle> = emptyList()
    private var multicast: WifiManager.MulticastLock? = null

    fun start(): TvFinder {
        multicast = runCatching {
            app.getSystemService(WifiManager::class.java)?.createMulticastLock("droplet-tv-find")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }.getOrNull()
        browse()
        main.postDelayed(rebrowse, REBROWSE_MS)
        main.postDelayed(scanIfQuiet, FIRST_SCAN_MS)
        return this
    }

    override fun stop() {
        synchronized(lock) {
            if (stopped) return
            stopped = true
        }
        main.removeCallbacks(rebrowse)
        main.removeCallbacks(scanIfQuiet)
        browses.forEach { it.stop() }
        browses = emptyList()
        scope.cancel()
        runCatching { multicast?.release() }
        multicast = null
    }

    // --- mDNS -------------------------------------------------------------------------------

    private fun browse() {
        browses.forEach { it.stop() }
        browses = listOfNotNull(
            runCatching {
                Discovery.browseNamed(app, Tv.SERVICE_TYPE, Tv::parseFound, { list ->
                    synchronized(lock) { list.forEach { remote[it.service ?: it.host] = it } }
                    publish()
                })
            }.getOrNull(),
            runCatching {
                Discovery.browseNamed(app, CAST_TYPE, { name, host, port, attrs -> parseCast(name, host, port, attrs) }, { list -> list.forEach { consider(it) } })
            }.getOrNull(),
        )
    }

    /** Starts the browses again: NsdManager asks the network afresh on each start. */
    private val rebrowse = object : Runnable {
        override fun run() {
            if (stopped) return
            browse()
            main.postDelayed(this, REBROWSE_MS)
        }
    }

    // --- the scan -----------------------------------------------------------------------------

    private val scanIfQuiet = object : Runnable {
        override fun run() {
            if (stopped) return
            if (snapshot().isEmpty()) scan()
            main.postDelayed(this, RESCAN_MS)
        }
    }

    private fun scan() {
        val hosts = neighbours()
        if (hosts.isEmpty()) return
        scope.launch {
            val gate = Semaphore(SCAN_PARALLEL)
            hosts.map { host -> async { gate.withPermit { consider(Tv.Found(scanName(host), host, TvCatalog.API_PORT, null, null)) } } }.awaitAll()
        }
    }

    /** The other addresses of the phone's own Wi-Fi, at most one /24 around it. */
    private fun neighbours(): List<String> {
        val cm = app.getSystemService(ConnectivityManager::class.java) ?: return emptyList()
        val props = runCatching { cm.getLinkProperties(cm.activeNetwork) }.getOrNull() ?: return emptyList()
        val own = props.linkAddresses.firstOrNull { it.address is Inet4Address && it.prefixLength in 16..30 } ?: return emptyList()
        val b = own.address.address
        if (!TvCatalog.isLocal(own.address)) return emptyList()
        val mine = b[3].toInt() and 0xFF
        val prefix = "${b[0].toInt() and 0xFF}.${b[1].toInt() and 0xFF}.${b[2].toInt() and 0xFF}."
        return (1..254).filter { it != mine }.map { prefix + it }
    }

    // --- checking a candidate ---------------------------------------------------------------

    /** Lists [f] once its remote port answers, unless the remote service already has that TV. */
    private fun consider(f: Tv.Found) {
        synchronized(lock) {
            if (stopped || remote.values.any { it.host == f.host } || !probed.add(f.host)) return
        }
        scope.launch {
            if (portOpen(f.host, f.port)) {
                synchronized(lock) { if (!stopped) extra[f.host] = f }
                publish()
            } else {
                // a TV still waking up may answer on a later pass
                synchronized(lock) { probed.remove(f.host) }
            }
        }
    }

    private fun portOpen(host: String, port: Int): Boolean = runCatching {
        Socket().use { it.connect(InetSocketAddress(host, port), PROBE_TIMEOUT_MS) }
        true
    }.getOrDefault(false)

    // --- the list -----------------------------------------------------------------------------

    private fun snapshot(): List<Tv.Found> = synchronized(lock) {
        val fromRemote = remote.values.toList()
        val hosts = fromRemote.map { it.host }.toSet()
        fromRemote + extra.values.filter { it.host !in hosts }
    }

    private fun publish() {
        val list = snapshot()
        main.post { if (!stopped) onChange(list) }
    }

    companion object {
        const val CAST_TYPE = "_googlecast._tcp"
        private const val REBROWSE_MS = 8_000L
        private const val FIRST_SCAN_MS = 4_000L
        private const val RESCAN_MS = 15_000L
        private const val PROBE_TIMEOUT_MS = 400
        private const val SCAN_PARALLEL = 48

        /** A Cast announcement as a TV to check: its friendly name (`fn`) and address, on the remote port. */
        fun parseCast(service: String, host: String?, port: Int, attrs: Map<String, ByteArray?>): Tv.Found? {
            if (host.isNullOrBlank()) return null
            val ip = TvCatalog.literal(host) ?: return null
            if (!TvCatalog.isLocal(ip)) return null
            val fn = attrs.entries.firstOrNull { it.key.equals("fn", ignoreCase = true) }?.value?.toString(Charsets.UTF_8)?.trim()
            val name = (fn?.takeIf { it.isNotEmpty() } ?: Tv.unescape(service).trim()).ifEmpty { "TV" }.take(64)
            return Tv.Found(name, host, TvCatalog.API_PORT, null, null)
        }

        fun scanName(host: String) = "TV at $host"
    }
}

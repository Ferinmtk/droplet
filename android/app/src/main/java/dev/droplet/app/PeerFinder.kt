package dev.droplet.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import dev.droplet.app.mesh.MeshNode
import dev.droplet.app.mesh.PeerScan
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket

/**
 * What the Pair screen does, while it's open, to find droplet devices that
 * mDNS doesn't show (the same idea as the TV finder, [dev.droplet.app.tv.TvFinder]):
 *
 * - It holds a Wi-Fi multicast lock: some phones (MIUI among them) drop
 *   multicast to save power, and with it the other devices' announcements.
 * - A few seconds after it opens, and then every so often, it tries the mesh
 *   port on the other addresses of the phone's own /24 ([PeerScan]) and asks
 *   each one that answers who it is ([MeshNode.helloAt]), so a find shows its
 *   real name and pairs with a tap. Devices already listed are skipped.
 *
 * Only on Wi-Fi, Ethernet or a hotspot this phone serves, with a private
 * IPv4 address: never on mobile data.
 */
internal class PeerFinder(context: Context) {
    private val app = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var stopped = false
    private var running: Job? = null
    private var multicast: WifiManager.MulticastLock? = null

    fun start(): PeerFinder {
        multicast = runCatching {
            app.getSystemService(WifiManager::class.java)?.createMulticastLock("droplet-pair")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }.getOrNull()
        main.postDelayed(tick, FIRST_SCAN_MS)
        return this
    }

    fun stop() {
        if (stopped) return
        stopped = true
        main.removeCallbacks(tick)
        scope.cancel()
        runCatching { multicast?.release() }
        multicast = null
    }

    private val tick = object : Runnable {
        override fun run() {
            if (stopped) return
            val node = Mesh.node
            if (node != null && running?.isActive != true) running = scope.launch { scan(node) }
            main.postDelayed(this, RESCAN_MS)
        }
    }

    private suspend fun scan(node: MeshNode) {
        val hosts = PeerScan.toProbe(PeerScan.targets(ownSubnets()), node.nearbyWithoutScan())
        if (hosts.isEmpty()) return
        val ports = listOf(MeshNode.DEFAULT_PORT, node.listeningPort, node.gatewayPort).filter { it in 1..65535 }.distinct()
        val gate = Semaphore(PARALLEL)
        kotlinx.coroutines.coroutineScope {
            hosts.map { host ->
                async {
                    gate.withPermit {
                        for (port in ports) {
                            if (stopped) return@withPermit
                            if (portOpen(host, port)) {
                                // the hello has its own timeouts; one device answers on one port
                                if (node.helloAt(host, port) != null) return@withPermit
                            }
                        }
                    }
                }
            }.awaitAll()
        }
    }

    private fun portOpen(host: String, port: Int): Boolean = runCatching {
        Socket().use { it.connect(InetSocketAddress(host, port), PROBE_TIMEOUT_MS) }
        true
    }.getOrDefault(false)

    /** This phone's IPv4 addresses and prefix lengths on Wi-Fi, Ethernet and a hotspot it serves. */
    private fun ownSubnets(): List<Pair<String, Int>> {
        val out = ArrayList<Pair<String, Int>>()
        runCatching {
            val cm = app.getSystemService(ConnectivityManager::class.java)
            @Suppress("DEPRECATION")
            for (net in cm.allNetworks) {
                val nc = cm.getNetworkCapabilities(net) ?: continue
                if (nc.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                if (!nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && !nc.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) continue
                cm.getLinkProperties(net)?.linkAddresses?.forEach { la ->
                    (la.address as? Inet4Address)?.let { out += it.hostAddress.orEmpty() to la.prefixLength }
                }
            }
        }
        // a hotspot this phone serves isn't one of its networks: its interface is
        runCatching {
            for (ni in NetworkInterface.getNetworkInterfaces()) {
                val name = ni.name.lowercase()
                if (!ni.isUp || ni.isLoopback || HOTSPOT_NAMES.none { name.startsWith(it) }) continue
                for (ia in ni.interfaceAddresses) {
                    (ia.address as? Inet4Address)?.let { out += it.hostAddress.orEmpty() to ia.networkPrefixLength.toInt() }
                }
            }
        }
        return out.distinct()
    }

    companion object {
        private const val FIRST_SCAN_MS = 4_000L
        private const val RESCAN_MS = 20_000L
        private const val PROBE_TIMEOUT_MS = 350
        private const val PARALLEL = 32
        /** Wi-Fi and hotspot interfaces (not rmnet or ccmni, which are mobile data). */
        private val HOTSPOT_NAMES = listOf("wlan", "swlan", "ap", "softap", "eth")
    }
}

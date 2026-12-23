package dev.droplet.app.mesh

/**
 * Finding droplet devices on this Wi-Fi when mDNS doesn't get through (some
 * phones never announce, some routers drop multicast): while the Pair screen
 * is open, the phone tries the mesh port on the other addresses of its own
 * /24 and asks each one that answers who it is, with the same hello as on a
 * hotspot ([Hotspot.ask]). The device asked lists this phone in turn, so the
 * two find each other even if only one of them scans.
 *
 * Like mDNS, a find is only a hint: pairing and its code are unchanged.
 * This is the pure part; the scanning itself is [dev.droplet.app.PeerFinder].
 */
object PeerScan {
    /** How long a device found by the scan stays listed without answering again. */
    const val FOUND_TTL_MS = 90_000L
    /** At most this many addresses per scan (two /24s). */
    const val MAX_TARGETS = 508

    /** A private IPv4 address (10/8, 172.16/12, 192.168/16): a home or office network, never mobile data. */
    fun isPrivate4(ip: String): Boolean {
        val b = octets(ip) ?: return false
        return b[0] == 10 || (b[0] == 172 && b[1] in 16..31) || (b[0] == 192 && b[1] == 168)
    }

    /**
     * The addresses to try, given this device's own IPv4 addresses with their
     * prefix lengths (on Wi-Fi, Ethernet or a hotspot it serves): the rest of
     * each one's subnet, but never more than the /24 around it. Not this
     * device's own addresses, nor the network and broadcast addresses.
     */
    fun targets(own: List<Pair<String, Int>>): List<String> {
        val mine = own.map { it.first }.toSet()
        val out = LinkedHashSet<String>()
        for ((ip, prefix) in own) {
            if (!isPrivate4(ip) || prefix !in 8..30) continue
            val b = octets(ip) ?: continue
            val bits = maxOf(prefix, 24)
            val size = 1 shl (32 - bits)
            val start = b[3] and (size - 1).inv() and 0xFF
            for (last in (start + 1) until (start + size - 1)) {
                val a = "${b[0]}.${b[1]}.${b[2]}.$last"
                if (a !in mine) out += a
            }
        }
        return out.take(MAX_TARGETS)
    }

    /** [targets] less the addresses of devices already listed ([listed]): those are found already. */
    fun toProbe(targets: List<String>, listed: Collection<Seen>): List<String> {
        val skip = listed.flatMap { it.addresses }.toSet()
        return targets.filter { it !in skip }
    }

    /**
     * One entry per device, the earlier lists first (mDNS, then the gateway,
     * then the scan): a device found two ways is listed once, the first way.
     * [own] is this device's fingerprint, never listed.
     */
    fun merge(own: String, vararg lists: List<Seen>): List<Seen> {
        val fps = HashSet<String>()
        val out = ArrayList<Seen>()
        for (list in lists) for (s in list) if (s.fp != own && fps.add(s.fp)) out += s
        return out
    }

    private fun octets(ip: String): IntArray? {
        val parts = ip.trim().split('.')
        if (parts.size != 4) return null
        val out = IntArray(4)
        for (i in 0..3) {
            val p = parts[i]
            if (p.isEmpty() || p.length > 3 || !p.all { it.isDigit() }) return null
            out[i] = p.toInt().takeIf { it in 0..255 } ?: return null
        }
        return out
    }

    /** The devices the scan found, by fingerprint, each for [FOUND_TTL_MS] after it last answered. */
    class Finds(private val clock: () -> Long = System::currentTimeMillis) {
        private val found = LinkedHashMap<String, Pair<Seen, Long>>()

        /** Lists (or refreshes) [s]; true if it wasn't listed before. */
        @Synchronized
        fun put(s: Seen): Boolean {
            val now = clock()
            prune(now)
            val fresh = s.fp !in found
            found[s.fp] = s to now + FOUND_TTL_MS
            return fresh
        }

        @Synchronized
        fun peers(): List<Seen> {
            prune(clock())
            return found.values.map { it.first }
        }

        private fun prune(now: Long) {
            found.values.removeAll { it.second <= now }
        }
    }
}

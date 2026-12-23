package dev.droplet.app

import android.net.nsd.NsdServiceInfo
import dev.droplet.app.mesh.PeerScan
import dev.droplet.app.mesh.Seen
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Finding peers when mDNS fails: which addresses the Pair screen's scan
 * tries, how its finds merge with mDNS, and the short TXT set the
 * announcement falls back to.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class PeerScanTest {
    private fun seen(fp: Char, address: String, name: String = "dev") =
        Seen(fp.toString().repeat(64), "0123456789abcdef", name, "android", emptyList(), "", 1739, listOf(address))

    @Test
    fun onlyPrivateIpv4IsScanned() {
        assertTrue(PeerScan.isPrivate4("192.168.8.8"))
        assertTrue(PeerScan.isPrivate4("10.0.0.2"))
        assertTrue(PeerScan.isPrivate4("172.16.0.1"))
        assertTrue(PeerScan.isPrivate4("172.31.255.1"))
        assertFalse(PeerScan.isPrivate4("172.32.0.1"))
        assertFalse(PeerScan.isPrivate4("100.64.0.1"))      // mobile carriers and the tailnet
        assertFalse(PeerScan.isPrivate4("8.8.8.8"))
        assertFalse(PeerScan.isPrivate4("fd00::1"))
        assertFalse(PeerScan.isPrivate4("192.168.1"))
        assertFalse(PeerScan.isPrivate4("192.168.1.256"))
        assertTrue(PeerScan.targets(listOf("100.70.1.2" to 10, "8.8.8.8" to 24)).isEmpty())
    }

    @Test
    fun theOwnSlash24LessThisPhone() {
        val t = PeerScan.targets(listOf("192.168.8.8" to 24))
        assertEquals(253, t.size)
        assertEquals("192.168.8.1", t.first())
        assertEquals("192.168.8.254", t.last())
        assertFalse("192.168.8.8" in t)
        assertFalse("192.168.8.0" in t)
        assertFalse("192.168.8.255" in t)
        // a bigger network: only the /24 around this phone
        val wide = PeerScan.targets(listOf("10.1.7.20" to 16))
        assertEquals(253, wide.size)
        assertTrue(wide.all { it.startsWith("10.1.7.") })
        // a smaller one: only its own addresses
        assertEquals(listOf("192.168.43.2", "192.168.43.3", "192.168.43.4", "192.168.43.5", "192.168.43.6"),
            PeerScan.targets(listOf("192.168.43.1" to 29)))
        // the same subnet twice (Wi-Fi and its interface) is scanned once; two subnets both
        assertEquals(253, PeerScan.targets(listOf("192.168.8.8" to 24, "192.168.8.8" to 24)).size)
        assertEquals(253 + 253, PeerScan.targets(listOf("192.168.8.8" to 24, "192.168.43.1" to 24)).size)
        assertTrue(PeerScan.targets(listOf("192.168.8.8" to 32, "192.168.8.8" to 31)).isEmpty())
    }

    @Test
    fun listedDevicesArentAskedAgain() {
        val targets = listOf("192.168.8.4", "192.168.8.7", "192.168.8.9")
        assertEquals(listOf("192.168.8.9"), PeerScan.toProbe(targets, listOf(seen('a', "192.168.8.4"),
            seen('b', "192.168.8.7"))))
    }

    @Test
    fun scanFindsMergeWithMdnsOncePerDevice() {
        val own = "f".repeat(64)
        val laptop = seen('a', "192.168.8.4", "laptop")
        val phoneByScan = seen('b', "192.168.8.9", "phone")
        val laptopByScan = seen('a', "192.168.8.7", "laptop again")
        val me = Seen(own, "0123456789abcdef", "me", "android", emptyList(), "", 1739, listOf("192.168.8.8"))
        val out = PeerScan.merge(own, listOf(laptop), emptyList(), listOf(phoneByScan, laptopByScan, me))
        assertEquals(listOf(laptop, phoneByScan), out)
    }

    @Test
    fun scanFindsExpire() {
        var now = 1_000L
        val finds = PeerScan.Finds { now }
        val phone = seen('b', "192.168.8.9")
        assertTrue(finds.put(phone))
        assertFalse(finds.put(phone))       // answered again: refreshed, not new
        now += PeerScan.FOUND_TTL_MS - 1
        assertEquals(listOf(phone), finds.peers())
        now += 1
        assertTrue(finds.peers().isEmpty())
        assertTrue(finds.put(phone))
    }

    @Test
    fun theShortTxtSetKeepsWhatFindingNeeds() {
        val full = linkedMapOf("id" to "0123456789abcdef", "fp" to "ab".repeat(32), "name" to "Redmi", "os" to "android",
            "caps" to "a,b,c", "hub" to "", "v" to "1")
        val short = NsdPeerDirectory.minimalTxt(full)
        assertEquals(listOf("id", "fp", "v", "name", "os"), short.keys.toList())
        assertEquals("Redmi", short["name"])
        // still a usable announcement for the other side
        val attrs = short.mapValues { it.value.toByteArray() }
        val parsed = NsdPeerDirectory.parse("192.168.8.8", 1739, attrs)!!
        assertEquals("redmi", parsed.name.lowercase())
        assertTrue(parsed.caps.isEmpty())
        // keys that aren't there stay out
        assertEquals(mapOf("id" to "x"), NsdPeerDirectory.minimalTxt(mapOf("id" to "x", "caps" to "y")))
    }

    /** How the announcement used to be built: `port` inside `apply` is NsdServiceInfo's own. */
    private class OldAnnouncement {
        private var port = 1739
        fun build(): NsdServiceInfo = NsdServiceInfo().apply { setPort(port) }
    }

    @Test
    fun theAnnouncementCarriesThePort() {
        // the cause of phones never announcing: the port was 0, and NsdManager.registerService throws on that
        assertEquals(0, OldAnnouncement().build().port)
        val txt = linkedMapOf("id" to "0123456789abcdef", "fp" to "ab".repeat(32), "name" to "Redmi", "os" to "android",
            "caps" to "a,b", "hub" to "", "v" to "1")
        val info = NsdPeerDirectory.serviceInfo(txt, 1739)
        assertEquals(1739, info.port)
        assertEquals(NsdPeerDirectory.SERVICE_TYPE, info.serviceType)
        assertEquals("Redmi 012345", info.serviceName)
        assertEquals("ab".repeat(32), String(info.attributes["fp"]!!))
        // a record too long for TXT is left out, not the whole announcement
        val skipped = ArrayList<String>()
        val long = NsdPeerDirectory.serviceInfo(txt + ("caps" to "x".repeat(300)), 1739) { k, _ -> skipped += k }
        assertEquals(listOf("caps"), skipped)
        assertEquals("0123456789abcdef", String(long.attributes["id"]!!))
    }

    @Test
    fun announcingRetriesBackOff() {
        assertEquals(listOf(2_000L, 5_000L, 15_000L, 60_000L, 60_000L, 60_000L), (0..5).map { NsdPeerDirectory.retryDelay(it) })
        assertEquals("Redmi Note 11E Pro 012345", NsdPeerDirectory.serviceName(mapOf("name" to "Redmi Note 11E Pro!", "id" to "0123456789ab")))
        assertEquals("droplet 012345", NsdPeerDirectory.serviceName(mapOf("name" to "***", "id" to "0123456789ab")))
    }
}

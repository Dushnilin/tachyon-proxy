package org.tachyon.vpn

import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.NetworkInterface

/**
 * Помощник расчёта локальных маршрутов, подсетей LAN и интерфейсов точки доступа (Hotspot / Tethering).
 */
object NetworkRouteUtils {

    /**
     * ULA `fc00::/7` за вычетом FakeIP-диапазона `fc00::/18`,
     * чтобы локальные сети не заслоняли синтетические адреса FakeIP.
     */
    val ULA_EXCLUDING_FAKEIP_V6: List<Pair<String, Int>> = listOf(
        "fd00::" to 8,
        "fc80::" to 9,
        "fc40::" to 10,
        "fc20::" to 11,
        "fc10::" to 12,
        "fc08::" to 13,
        "fc04::" to 14,
        "fc02::" to 15,
        "fc01::" to 16,
        "fc00:8000::" to 17,
        "fc00:4000::" to 18,
    )

    data class LocalBypassSnapshot(
        val v4: List<Pair<String, Int>>,
        val v6: List<Pair<String, Int>>,
        val tetherIfaces: List<String>,
        val dynamicSignature: String,
    )

    fun isTetheringInterface(name: String): Boolean {
        val lower = name.lowercase()
        return lower.startsWith("ap") ||
            lower.startsWith("swlan") ||
            lower.startsWith("softap") ||
            lower.startsWith("rndis") ||
            lower.startsWith("usb") ||
            lower.startsWith("ncm") ||
            lower.startsWith("bt-pan") ||
            lower.startsWith("wlan1") ||
            lower.startsWith("wlan2") ||
            lower.startsWith("p2p-")
    }

    fun isCellularInterface(name: String): Boolean {
        val lower = name.lowercase()
        return lower.startsWith("rmnet") ||
            lower.startsWith("ccmni") ||
            lower.startsWith("pdp") ||
            lower.startsWith("wwan") ||
            lower.startsWith("clat") ||
            lower.startsWith("v4-rmnet")
    }

    fun parseIpv4Cidr(ipStr: String, prefix: Int): Pair<Long, Long>? {
        if (prefix !in 0..32) return null
        val addr = runCatching { InetAddress.getByName(ipStr) }.getOrNull() as? Inet4Address ?: return null
        val b = addr.address
        val raw = ((b[0].toLong() and 0xFFL) shl 24) or
            ((b[1].toLong() and 0xFFL) shl 16) or
            ((b[2].toLong() and 0xFFL) shl 8) or
            (b[3].toLong() and 0xFFL)
        val mask = if (prefix == 0) 0L else (0xFFFFFFFFL shl (32 - prefix)) and 0xFFFFFFFFL
        val start = raw and mask
        val end = start or (mask.inv() and 0xFFFFFFFFL)
        return start to end
    }

    fun longToIpv4(ip: Long): String =
        "${(ip shr 24) and 0xFF}.${(ip shr 16) and 0xFF}.${(ip shr 8) and 0xFF}.${ip and 0xFF}"

    fun subtractIpv4Cidrs(excludedCidrs: List<Pair<String, Int>>): List<Pair<String, Int>> {
        val intervals = excludedCidrs.mapNotNull { (ip, prefix) -> parseIpv4Cidr(ip, prefix) }
        if (intervals.isEmpty()) return listOf("0.0.0.0" to 0)
        val out = ArrayList<Pair<String, Int>>(64)
        fun walk(start: Long, prefix: Int) {
            val size = 1L shl (32 - prefix)
            val end = start + size - 1L
            var anyOverlap = false
            for ((exStart, exEnd) in intervals) {
                if (exStart <= start && exEnd >= end) {
                    return
                }
                if (exStart <= end && exEnd >= start) {
                    anyOverlap = true
                }
            }
            if (!anyOverlap) {
                out.add(longToIpv4(start) to prefix)
                return
            }
            if (prefix >= 32) return
            val half = size ushr 1
            walk(start, prefix + 1)
            walk(start + half, prefix + 1)
        }
        walk(0L, 0)
        return out
    }

    private fun maskIpv6Prefix(bytes: ByteArray, prefix: Int): ByteArray {
        val masked = ByteArray(16)
        var rem = prefix
        for (i in 0 until 16) {
            val b = bytes[i].toInt() and 0xFF
            masked[i] = when {
                rem >= 8 -> {
                    rem -= 8
                    b.toByte()
                }
                rem > 0 -> {
                    val m = (0xFF shl (8 - rem)) and 0xFF
                    rem = 0
                    (b and m).toByte()
                }
                else -> 0
            }
        }
        return masked
    }

    private fun isFakeIpV6Network(netBytes: ByteArray): Boolean {
        // FakeIP v6: fc00::/18 -> первый байт 0xFC, второй байт 0x00, верхние 2 бита третьего байта == 0
        return (netBytes[0].toInt() and 0xFF) == 0xFC &&
            (netBytes[1].toInt() and 0xFF) == 0x00 &&
            ((netBytes[2].toInt() and 0xC0) == 0x00)
    }

    fun collectLocalBypassCidrs(): LocalBypassSnapshot {
        val v4 = linkedSetOf(
            "10.0.0.0" to 8,
            "169.254.0.0" to 16,
            "172.16.0.0" to 15,
            "172.18.0.0" to 16,
            "172.20.0.0" to 14,
            "172.24.0.0" to 13,
            "192.168.0.0" to 16,
            "224.0.0.0" to 4,
            "255.255.255.255" to 32,
        )
        val v6 = linkedSetOf<Pair<String, Int>>().apply {
            addAll(ULA_EXCLUDING_FAKEIP_V6)
            add("fe80::" to 10)
            add("ff00::" to 8)
        }

        // Не затрагиваем адрес TUN (172.19.0.1/30) и FakeIP (198.18.0.0/15).
        val reservedTun = parseIpv4Cidr("172.19.0.0", 16)!!
        val reservedFakeIp = parseIpv4Cidr("198.18.0.0", 15)!!
        val dynamicParts = ArrayList<String>()
        val tetherIfaces = ArrayList<String>()

        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                val name = iface.name.lowercase()
                if (name == "lo" ||
                    name.startsWith("tun") ||
                    name.startsWith("ppp") ||
                    name.startsWith("wg") ||
                    !iface.isUp ||
                    iface.isLoopback ||
                    isCellularInterface(name)
                ) {
                    continue
                }
                val isTether = isTetheringInterface(name)
                if (isTether) {
                    tetherIfaces.add(iface.name)
                }
                for (ia in iface.interfaceAddresses) {
                    when (val addr = ia.address) {
                        is Inet4Address -> {
                            if (addr.isLoopbackAddress) continue
                            val prefix = ia.networkPrefixLength.toInt().coerceIn(8, 30)
                            val interval = parseIpv4Cidr(addr.hostAddress ?: continue, prefix) ?: continue
                            val overlapsTun = interval.first <= reservedTun.second && interval.second >= reservedTun.first
                            val overlapsFake = interval.first <= reservedFakeIp.second && interval.second >= reservedFakeIp.first
                            if (!overlapsTun && !overlapsFake) {
                                val netStr = longToIpv4(interval.first)
                                v4.add(netStr to prefix)
                                dynamicParts.add("$name:$netStr/$prefix")
                            }
                        }
                        is Inet6Address -> {
                            if (addr.isLoopbackAddress || addr.isLinkLocalAddress || addr.isMulticastAddress) continue
                            val prefix = ia.networkPrefixLength.toInt().coerceIn(32, 128)
                            val masked = maskIpv6Prefix(addr.address, prefix)
                            if (prefix < 18 || isFakeIpV6Network(masked)) continue
                            val netAddr = InetAddress.getByAddress(masked).hostAddress ?: continue
                            v6.add(netAddr to prefix)
                            dynamicParts.add("$name:$netAddr/$prefix")
                        }
                    }
                }
            }
        }

        tetherIfaces.sort()
        dynamicParts.sort()
        val sig = "${tetherIfaces.joinToString(",")}|${dynamicParts.joinToString(",")}"
        return LocalBypassSnapshot(
            v4 = v4.toList(),
            v6 = v6.toList(),
            tetherIfaces = tetherIfaces,
            dynamicSignature = sig,
        )
    }
}

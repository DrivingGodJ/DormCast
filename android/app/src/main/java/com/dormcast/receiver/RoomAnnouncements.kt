package com.dormcast.receiver

import org.json.JSONObject
import java.net.Inet4Address
import java.net.InetAddress

data class DiscoveredHost(
    val serviceName: String, val displayName: String, val hostAddress: String,
    val port: Int, val tailnet: Boolean = false
)

internal object RoomAnnouncements {
    const val PORT = 41642
    private val roomId = Regex("dormcast-[a-f0-9]{8,24}")

    fun isTailnet(ip: InetAddress): Boolean = ip is Inet4Address &&
        ip.address[0].toInt() == 100 && ip.address[1].toInt() in 64..127

    fun parse(source: InetAddress, data: ByteArray, size: Int): DiscoveredHost? {
        if (size !in 1..1200 || !isTailnet(source)) return null
        return runCatching {
            val packet = JSONObject(String(data, 0, size, Charsets.UTF_8))
            val id = packet.get("id") as String
            val port = packet.get("port") as Int
            val name = packet.get("name") as String
            if (packet.get("v") != "dormcast/1" || !roomId.matches(id) || port !in 1024..65535 ||
                name.isBlank() || name.length > 128 || name.any { it.isISOControl() }) return null
            DiscoveredHost("$id-$port", name.trim(), source.hostAddress ?: return null, port, true)
        }.getOrNull()
    }

    fun merge(lan: Collection<DiscoveredHost>, vpn: Collection<DiscoveredHost>) =
        (lan + vpn).distinctBy { it.serviceName.lowercase() }.sortedBy { it.serviceName }
}

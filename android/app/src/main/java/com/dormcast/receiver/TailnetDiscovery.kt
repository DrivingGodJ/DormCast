package com.dormcast.receiver

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import kotlin.concurrent.thread

/** Only listen on the VPN IPv4 address. Never open a wildcard socket on cellular or Wi-Fi. */
internal class TailnetDiscovery(context: Context, private val receive: (DiscoveredHost) -> Unit) {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    @Volatile private var active = true
    @Volatile private var socket: DatagramSocket? = null

    @Suppress("DEPRECATION")
    private fun vpnAddress(): InetAddress? = manager.allNetworks.filter {
        manager.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
    }.flatMap { network ->
        manager.getLinkProperties(network)?.linkAddresses.orEmpty().map { it.address }
    }.singleOrNull { RoomAnnouncements.isTailnet(it) }

    fun start() = thread(name = "DormCast discovery", isDaemon = true) {
        while (active) {
            val address = runCatching { vpnAddress() }.getOrNull()
            if (address != null) {
                try {
                    DatagramSocket(null).use { udp ->
                        socket = udp
                        udp.bind(InetSocketAddress(address, RoomAnnouncements.PORT))
                        udp.soTimeout = 1000
                        val data = ByteArray(1201)
                        var checkAt = SystemClock.elapsedRealtime() + 4000
                        while (active) {
                            if (SystemClock.elapsedRealtime() >= checkAt) {
                                if (vpnAddress() != address) break
                                checkAt = SystemClock.elapsedRealtime() + 4000
                            }
                            val packet = DatagramPacket(data, data.size)
                            try { udp.receive(packet) } catch (_: SocketTimeoutException) { continue }
                            RoomAnnouncements.parse(packet.address, data, packet.length)?.let(receive)
                        }
                    }
                } catch (_: Exception) {
                    // Tailscale may be restarting. Keep LAN browsing independent.
                } finally { socket = null }
            }
            if (active) Thread.sleep(2500)
        }
    }

    fun stop() {
        active = false
        socket?.close()
    }
}

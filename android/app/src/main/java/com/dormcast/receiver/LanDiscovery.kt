package com.dormcast.receiver

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import java.net.Inet4Address

class LanDiscovery(
    private val context: Context,
    private val onChanged: (List<DiscoveredHost>) -> Unit
) {
    private val main = Handler(Looper.getMainLooper())
    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private data class Seen(val host: DiscoveredHost, val time: Long = SystemClock.elapsedRealtime())
    private val lan = mutableMapOf<String, Seen>()
    private val vpn = mutableMapOf<String, Seen>()
    private var last: List<DiscoveredHost>? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var listener: NsdManager.DiscoveryListener? = null
    private var tailnet: TailnetDiscovery? = null
    private var nextBrowse = 0L
    private var generation = 0
    private val refresh = object : Runnable {
        override fun run() {
            if (tailnet == null) return
            val now = SystemClock.elapsedRealtime()
            vpn.values.removeAll { now - it.time > 11000 }
            lan.values.removeAll { now - it.time > 32000 }
            if (now >= nextBrowse) {
                nextBrowse = now + 14000
                browse()
            }
            publish()
            main.postDelayed(this, 2000)
        }
    }

    fun start() {
        if (tailnet != null) return
        val epoch = ++generation
        tailnet = TailnetDiscovery(context) { host ->
            main.post {
                if (epoch == generation) {
                    vpn[host.serviceName] = Seen(host)
                    publish()
                }
            }
        }.also { it.start() }
        runCatching {
            val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wifi.createMulticastLock("DormCastMdns").apply {
                setReferenceCounted(false)
                acquire()
            }
        }
        nextBrowse = 0
        refresh.run()
    }

    private fun endBrowse() {
        val current = listener
        listener = null
        if (current != null) runCatching { nsd.stopServiceDiscovery(current) }
    }

    // Android NSD only permits one outstanding resolve on older releases.
    // Keep the last snapshot during re-browse and discard callbacks from old generations.
    private fun browse() {
        endBrowse()
        val current = object : NsdManager.DiscoveryListener {
            val pending = linkedMapOf<String, NsdServiceInfo>()
            val present = mutableSetOf<String>()
            var resolving = false

            @Suppress("DEPRECATION")
            fun resolveNext() {
                if (listener !== this || resolving || pending.isEmpty()) return
                val name = pending.keys.first()
                val info = pending.remove(name) ?: return
                val owner = this
                resolving = true
                fun finish(result: NsdServiceInfo?) {
                    main.post {
                        if (listener !== owner) return@post
                        resolving = false
                        val address = result?.host
                        if (result != null && address is Inet4Address && address.isSiteLocalAddress &&
                            result.port in 1024..65535 && name in present) {
                            val attrs = result.attributes
                            val label = attrs["name_b64"]?.let {
                                runCatching { String(Base64.decode(it, Base64.DEFAULT), Charsets.UTF_8) }.getOrNull()
                            } ?: attrs["name"]?.toString(Charsets.UTF_8)
                            lan[name] = Seen(DiscoveredHost(name, label?.trim()?.ifBlank { name } ?: name,
                                address.hostAddress ?: return@post, result.port))
                            publish()
                        }
                        resolveNext()
                    }
                }
                runCatching {
                    nsd.resolveService(info, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) = finish(null)
                        override fun onServiceResolved(resolved: NsdServiceInfo) = finish(resolved)
                    })
                }.onFailure { finish(null) }
            }
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                val name = serviceInfo.serviceName ?: return
                if (!name.startsWith("dormcast-", ignoreCase = true)) return
                main.post {
                    if (listener === this) {
                        present.add(name)
                        pending[name] = serviceInfo
                        resolveNext()
                    }
                }
            }
            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                val name = serviceInfo.serviceName ?: return
                main.post {
                    if (listener === this) {
                        present.remove(name)
                        pending.remove(name)
                        lan.remove(name)
                        publish()
                    }
                }
            }
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                main.post { if (listener === this) { endBrowse(); nextBrowse = 0 } }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
        }
        listener = current
        runCatching { nsd.discoverServices("_http._tcp.", NsdManager.PROTOCOL_DNS_SD, current) }
            .onFailure { endBrowse() }
    }

    fun stop() {
        generation++
        main.removeCallbacks(refresh)
        endBrowse()
        tailnet?.stop()
        tailnet = null
        multicastLock?.let { if (it.isHeld) runCatching { it.release() } }
        multicastLock = null
        lan.clear()
        vpn.clear()
        last = null
    }

    private fun publish() {
        val snapshot = RoomAnnouncements.merge(lan.values.map { it.host }, vpn.values.map { it.host })
        if (last != snapshot) {
            last = snapshot
            onChanged(snapshot)
        }
    }
}

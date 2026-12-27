package com.dormcast.receiver

import java.net.InetAddress
import org.junit.Assert.*
import org.junit.Test

class RoomAnnouncementsTest {
    private val notice = """{"v":"dormcast/1","id":"dormcast-12345678","port":8080,"name":"一起听","ip":"8.8.8.8"}"""
    private fun parse(message: String = notice, source: String = "100.126.2.3") =
        RoomAnnouncements.parse(InetAddress.getByName(source), message.toByteArray(), message.toByteArray().size)

    @Test fun boundedAndSourcePinned() {
        assertEquals("100.126.2.3", parse()?.hostAddress)
        assertEquals("一起听", parse()?.displayName)
        listOf("100.63.0.1", "100.128.0.1", "192.168.0.1", "127.0.0.1", "::1").forEach {
            assertNull(parse(source = it))
        }
        assertNull(parse(notice.replace("8080", "99999")))
        assertNull(parse(notice.replace("12345678", "A")))
        assertNull(parse("bad"))
        assertNull(parse("x".repeat(1201)))
    }

    @Test fun prefersLanAndFallsBackToVpn() {
        val vpn = parse()!!
        val lan = vpn.copy(hostAddress = "192.168.1.2", tailnet = false)
        assertEquals(listOf(lan), RoomAnnouncements.merge(listOf(lan), listOf(vpn)))
        assertEquals(listOf(vpn), RoomAnnouncements.merge(emptyList(), listOf(vpn)))
    }
}

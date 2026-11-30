package com.dormcast.receiver

import kotlin.math.max

data class ClockSample(val atMs: Double, val rttMs: Double, val offsetMs: Double)

class TimelineClock {
    private val gate = Any()
    private val samples = ArrayList<ClockSample>(24)
    private var lastGoodOffset: Double? = null

    val sampleCount: Int
        get() = synchronized(gate) { samples.size }

    val best: ClockSample?
        get() = synchronized(gate) { samples.minByOrNull { it.rttMs } }

    val ready: Boolean
        get() = synchronized(gate) {
            if (lastGoodOffset != null) return@synchronized true
            samples.size >= 3 && (samples.minByOrNull { it.rttMs }?.rttMs ?: Double.MAX_VALUE) <= 100.0
        }

    fun observe(t0: Double, t1: Double, t2: Double, t3: Double): Boolean {
        if (!t0.isFinite() || !t1.isFinite() || !t2.isFinite() || !t3.isFinite()) return false
        if (t3 < t0 || t2 < t1) return false
        val rtt = (t3 - t0) - (t2 - t1)
        if (rtt < -1.0 || rtt > 1000.0) return false
        val offset = ((t1 - t0) + (t2 - t3)) / 2.0
        synchronized(gate) {
            samples.add(ClockSample(t3, max(0.0, rtt), offset))
            samples.removeAll { t3 - it.atMs > 30000.0 }
            while (samples.size > 24) samples.removeAt(0)
            if (samples.size >= 3) {
                val min = samples.minByOrNull { it.rttMs }
                if (min != null && min.rttMs <= 100.0) {
                    lastGoodOffset = min.offsetMs
                }
            }
        }
        return true
    }

    fun clear() = synchronized(gate) {
        samples.clear()
        lastGoodOffset = null
    }

    fun serverNowMs(localNowMs: Double): Double? = synchronized(gate) {
        if (samples.size >= 3) {
            val min = samples.minByOrNull { it.rttMs }
            if (min != null && min.rttMs <= 100.0) {
                lastGoodOffset = min.offsetMs
                return@synchronized localNowMs + min.offsetMs
            }
        }
        lastGoodOffset?.let { localNowMs + it }
    }
}

package com.dormcast.receiver

import java.util.Arrays
import kotlin.math.floor
import kotlin.math.roundToLong

// 4-second stereo 48kHz circular buffer addressed strictly by monotonic source sample index.
class TimelinePcmBuffer(private val capacityFrames: Int = 48000 * 4) {
    private val gate = Any()
    private val samples = ShortArray(capacityFrames * 2)
    private val tags = LongArray(capacityFrames) { Long.MIN_VALUE }

    fun clear() = synchronized(gate) {
        Arrays.fill(samples, 0.toShort())
        Arrays.fill(tags, Long.MIN_VALUE)
    }

    fun write(startSample: Long, stereo: ShortArray, frameCount: Int) {
        synchronized(gate) {
            for (i in 0 until frameCount) {
                val at = startSample + i
                if (at < 0) continue
                val slot = (at % capacityFrames).toInt()
                samples[slot * 2] = stereo[i * 2]
                samples[slot * 2 + 1] = stereo[i * 2 + 1]
                tags[slot] = at
            }
        }
    }

    fun hasSample(at: Long): Boolean {
        if (at < 0) return false
        synchronized(gate) {
            val slot = (at % capacityFrames).toInt()
            return tags[slot] == at
        }
    }

    fun read(startPos: Double, step: Double, outStereo: ShortArray, frameCount: Int): Double {
        var pos = startPos
        synchronized(gate) {
            for (i in 0 until frameCount) {
                val at = floor(pos).toLong()
                val frac = (pos - at).toFloat()
                val inv = 1f - frac
                val l0 = sampleLocked(at, 0)
                val l1 = sampleLocked(at + 1, 0)
                val r0 = sampleLocked(at, 1)
                val r1 = sampleLocked(at + 1, 1)
                val l = (l0 * inv + l1 * frac).toInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
                val r = (r0 * inv + r1 * frac).toInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
                outStereo[i * 2] = l.toShort()
                outStereo[i * 2 + 1] = r.toShort()
                pos += step
            }
        }
        return pos
    }

    private fun sampleLocked(at: Long, ch: Int): Float {
        if (at < 0) return 0f
        val slot = (at % capacityFrames).toInt()
        return if (tags[slot] == at) samples[slot * 2 + ch].toFloat() else 0f
    }

    companion object {
        private const val WRAP_SPAN = 4294967296.0
        fun unwrap(rtpTimestamp: Long, referenceSample: Long): Long {
            val wraps = ((referenceSample.toDouble() - rtpTimestamp.toDouble()) / WRAP_SPAN).roundToLong()
            return rtpTimestamp + wraps * 4294967296L
        }
    }
}

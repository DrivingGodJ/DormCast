package com.dormcast.receiver

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTimestamp
import android.media.AudioTrack
import android.os.Build
import android.os.Process
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import io.github.jaredmdobson.OpusDecoder
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Arrays
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.roundToLong

data class PlayerUiState(
    val roomName: String = "宿舍之音",
    val hostLabel: String = "",
    val statusTitle: String = "未连接",
    val statusDetail: String = "请选择广播房间",
    val connected: Boolean = false,
    val locked: Boolean = false,
    val paused: Boolean = false,
    val syncEnabled: Boolean = true,
    val targetMs: Double = 250.0,
    val clockRttMs: Double? = null,
    val outputLatencyMs: Double = 0.0,
    val alignmentErrorMs: Double? = null,
    val hardwareOffsetMs: Int = 0,
    val songTitle: String = "等待播放",
    val songArtist: String = "48kHz 立体声",
    val songAlbum: String = "",
    val hostPlaying: Boolean = false,
    val hostHasSession: Boolean = false,
    val canPlay: Boolean = false,
    val canPause: Boolean = false,
    val canPrevious: Boolean = false,
    val canNext: Boolean = false,
    val positionSeconds: Double = 0.0,
    val durationSeconds: Double = 0.0,
    val positionAvailable: Boolean = false,
    val canSeek: Boolean = false,
    val positionUpdatedAtUnixMs: Long = 0L,
    val remoteEnabled: Boolean = false,
    val volumeAvailable: Boolean = false,
    val volumeLevel: Float = 0.5f,
    val volumeMuted: Boolean = false,
    val coverBitmap: Bitmap? = null,
    val remoteFeedback: String? = null
) {
    fun interpolatedPositionSeconds(nowWallMs: Long = System.currentTimeMillis()): Double {
        if (!positionAvailable || durationSeconds <= 0.0) return 0.0
        var pos = positionSeconds.coerceAtLeast(0.0)
        if (hostPlaying && positionUpdatedAtUnixMs > 0L) {
            val elapsedSec = (nowWallMs - positionUpdatedAtUnixMs).coerceAtLeast(0L) / 1000.0
            pos += elapsedSec
        }
        return pos.coerceIn(0.0, durationSeconds)
    }

    fun canRemoteSeek(): Boolean =
        connected && remoteEnabled && positionAvailable && canSeek && durationSeconds > 0.0
}

class NativeTimelinePlayer(
    private val context: Context,
    private val room: SavedRoom,
    private val onStateChanged: (PlayerUiState) -> Unit
) {
    private val prefs = context.getSharedPreferences("dormcast_native_rx", Context.MODE_PRIVATE)
    private val token: String = RoomStore.extractToken(room.joinUrl).orEmpty()
    private val httpClient = OkHttpClient.Builder()
        .proxy(java.net.Proxy.NO_PROXY)
        .followRedirects(false)
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .pingInterval(15, TimeUnit.SECONDS)
        .build()

    private val clock = TimelineClock()
    private val buffer = TimelinePcmBuffer(48000 * 4)
    private val decoder = OpusDecoder(48000, 2)
    private val decodeGate = Any()
    private val stateGate = Any()
    private val decodeScratch = ShortArray(1920 * 2)

    private val stopped = AtomicBoolean(false)
    private val ended = AtomicBoolean(false)
    private val connected = AtomicBoolean(false)
    private val locked = AtomicBoolean(false)
    private val paused = AtomicBoolean(false)
    private val syncEnabled = AtomicBoolean(true)
    private val receivedFrames = AtomicLong(0)
    private val timelineStartMs = AtomicInteger(40)
    private val hwOffsetMs = AtomicInteger(prefs.getInt("hw_offset_ms", 0).coerceIn(0, 1000))

    @Volatile private var coverToken: String? = token.takeIf { it.isNotBlank() }
    @Volatile private var activeSocket: WebSocket? = null
    @Volatile private var targetMs = 250.0
    @Volatile private var playoutTargetMs = 250.0
    @Volatile private var outputLatencyMs = 60.0
    @Volatile private var alignmentErrorMs: Double? = null
    @Volatile private var lastCoverRevision: String? = null
    @Volatile private var uiState = PlayerUiState(
        roomName = room.name,
        hostLabel = "${room.host}:${room.port}",
        statusTitle = "正在连接",
        statusDetail = "${room.host}:${room.port}",
        hardwareOffsetMs = hwOffsetMs.get()
    )

    private var networkThread: Thread? = null
    private var audioThread: Thread? = null

    private fun localNowMs(): Double = System.nanoTime() / 1_000_000.0

    fun currentState(): PlayerUiState = uiState

    fun start() {
        publishState(uiState)
        audioThread = Thread(::runAudioLoop, "DormCastAudioOut").apply { start() }
        networkThread = Thread(::runNetworkLoop, "DormCastStreamNet").apply { start() }
    }

    fun setPaused(pause: Boolean) {
        paused.set(pause)
        if (pause) {
            locked.set(false)
            updateState {
                copy(
                    paused = true,
                    locked = false,
                    statusTitle = if (this@NativeTimelinePlayer.connected.get()) "已暂停" else statusTitle,
                    statusDetail = "点击继续恢复收听"
                )
            }
            sendSyncReport(false)
        } else {
            updateState {
                copy(
                    paused = false,
                    statusTitle = if (this@NativeTimelinePlayer.connected.get()) "同步中" else statusTitle,
                    statusDetail = "正在对齐时间轴…"
                )
            }
        }
    }

    fun adjustHardwareOffset(deltaMs: Int): Int {
        val next = (hwOffsetMs.get() + deltaMs).coerceIn(0, 1000)
        hwOffsetMs.set(next)
        prefs.edit().putInt("hw_offset_ms", next).apply()
        updateState { copy(hardwareOffsetMs = next) }
        return next
    }

    fun reconnectNow() {
        ended.set(false)
        activeSocket?.cancel()
        updateState { copy(statusTitle = "正在重连", statusDetail = "${room.host}:${room.port}") }
    }

    fun sendControl(
        action: String,
        level: Float? = null,
        delta: Float? = null,
        muted: Boolean? = null,
        position: Double? = null
    ) {
        val sock = activeSocket ?: return
        val json = JSONObject().apply {
            put("type", "control")
            put("action", action)
            if (level != null) put("level", level.toDouble())
            if (delta != null) put("delta", delta.toDouble())
            if (muted != null) put("muted", muted)
            if (position != null && position.isFinite()) put("position", position)
        }
        sock.send(json.toString())
    }

    fun stop() {
        if (!stopped.compareAndSet(false, true)) return
        ended.set(true)
        activeSocket?.close(1000, "stopped")
        activeSocket = null
        audioThread?.join(1500)
        networkThread?.join(1500)
        httpClient.dispatcher.executorService.shutdown()
    }

    private fun updateState(transform: PlayerUiState.() -> PlayerUiState) {
        synchronized(stateGate) {
            val next = uiState.transform()
            uiState = next
            onStateChanged(next)
        }
    }

    private fun publishState(state: PlayerUiState) {
        synchronized(stateGate) {
            uiState = state
            onStateChanged(state)
        }
    }

    private fun runNetworkLoop() {
        var retries = 0
        while (!stopped.get() && !ended.get()) {
            val doneLatch = java.util.concurrent.CountDownLatch(1)
            clock.clear()
            buffer.clear()
            receivedFrames.set(0)
            locked.set(false)

            val request = Request.Builder()
                .url("ws://${room.host}:${room.port}/stream")
                .header("Origin", "http://${room.host}:${room.port}")
                .build()

            val ws = httpClient.newWebSocket(request, object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    retries = 0
                    val hello = JSONObject().apply {
                        put("type", "hello")
                        put("token", token)
                        put("name", "Android 原生客户端 (${Build.MODEL})")
                    }
                    if (webSocket.send(hello.toString())) {
                        activeSocket = webSocket
                    }
                }

                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    handleBinaryFrame(bytes.toByteArray())
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    runCatching { handleJsonMessage(JSONObject(text)) }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    if (code == 1008) {
                        ended.set(true)
                        updateState {
                            copy(
                                connected = false,
                                locked = false,
                                statusTitle = "连接被拒绝",
                                statusDetail = "请返回重新选择房间或扫码"
                            )
                        }
                    }
                    webSocket.close(code, reason)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    connected.set(false)
                    locked.set(false)
                    doneLatch.countDown()
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    connected.set(false)
                    locked.set(false)
                    if (!stopped.get() && !ended.get()) {
                        updateState {
                            copy(
                                connected = false,
                                locked = false,
                                statusTitle = "连接中断，重连中",
                                statusDetail = "请确认与主机在同一局域网"
                            )
                        }
                    }
                    doneLatch.countDown()
                }
            })

            var lastReportAt = 0L
            while (!stopped.get() && !ended.get() && doneLatch.count > 0) {
                val nowWall = System.currentTimeMillis()
                if (activeSocket === ws && (connected.get() || clock.sampleCount < 6)) {
                    val ping = JSONObject().apply {
                        put("type", "ping")
                        put("clientMs", localNowMs())
                    }
                    ws.send(ping.toString())
                    if (connected.get() && nowWall - lastReportAt >= 500L) {
                        lastReportAt = nowWall
                        sendSyncReport(!paused.get())
                    }
                }
                val intervalMs = if (clock.sampleCount < 6) 100L else 1000L
                doneLatch.await(intervalMs, TimeUnit.MILLISECONDS)
            }

            if (activeSocket === ws) activeSocket = null
            if (ended.get() || stopped.get()) break
            val backoff = min(1000L * (1L shl min(retries++, 3)), 8000L)
            try { Thread.sleep(backoff) } catch (_: InterruptedException) { break }
        }
    }

    private fun handleBinaryFrame(raw: ByteArray) {
        if (raw.size <= 8) return
        val bb = ByteBuffer.wrap(raw, 0, 8).order(ByteOrder.LITTLE_ENDIAN)
        val rtpUnsigned = bb.int.toLong() and 0xFFFFFFFFL
        val decodedSamples = synchronized(decodeGate) {
            if (stopped.get()) return
            runCatching {
                decoder.decode(raw, 8, raw.size - 8, decodeScratch, 0, 1920, false)
            }.getOrDefault(0)
        }
        if (decodedSamples <= 0) return

        val srvNow = clock.serverNowMs(localNowMs())
        val refSample = if (srvNow != null) {
            ((srvNow - timelineStartMs.get()) * 48.0).toLong()
        } else {
            rtpUnsigned
        }
        val unwrapped = TimelinePcmBuffer.unwrap(rtpUnsigned, refSample)
        buffer.write(unwrapped, decodeScratch, decodedSamples)
        receivedFrames.incrementAndGet()
    }

    private fun handleJsonMessage(msg: JSONObject) {
        when (msg.optString("type")) {
            "welcome" -> {
                connected.set(true)
                val ct = msg.optString("coverToken", "").takeIf { it.isNotBlank() }
                if (ct != null) coverToken = ct
                val name = msg.optString("name", room.name)
                syncEnabled.set(msg.optBoolean("syncEnabled", true))
                targetMs = msg.optDouble("syncTargetMs", 250.0)
                playoutTargetMs = msg.optDouble("playoutTargetMs", targetMs)
                timelineStartMs.set(msg.optInt("timelineStartMs", 40))
                val np = msg.optJSONObject("nowPlaying")
                val hc = msg.optJSONObject("hostControl")
                updateFromMetadata(np, hc)
                updateState {
                    copy(
                        roomName = if (name.isNotBlank()) name else roomName,
                        connected = true,
                        syncEnabled = this@NativeTimelinePlayer.syncEnabled.get(),
                        targetMs = this@NativeTimelinePlayer.targetMs,
                        statusTitle = if (this@NativeTimelinePlayer.paused.get()) "已暂停" else "同步中",
                        statusDetail = if (this@NativeTimelinePlayer.paused.get()) "点击继续恢复收听" else "正在校时与缓冲…"
                    )
                }
            }
            "pong" -> {
                val t0 = msg.optDouble("clientMs", Double.NaN)
                val t1 = msg.optDouble("serverReceiveMs", Double.NaN)
                val t2 = msg.optDouble("serverSendMs", Double.NaN)
                if (clock.observe(t0, t1, t2, localNowMs())) {
                    val rtt = clock.best?.rttMs
                    updateState { copy(clockRttMs = rtt) }
                }
            }
            "timeline" -> {
                msg.optJSONObject("sync")?.let { s ->
                    syncEnabled.set(s.optBoolean("enabled", true))
                    targetMs = s.optDouble("targetMs", targetMs)
                    playoutTargetMs = s.optDouble("playoutTargetMs", targetMs)
                }
                updateFromMetadata(msg.optJSONObject("nowPlaying"), msg.optJSONObject("hostControl"))
            }
            "host-state" -> updateFromMetadata(msg.optJSONObject("nowPlaying"), msg.optJSONObject("hostControl"))
            "control-result" -> {
                updateFromMetadata(msg.optJSONObject("nowPlaying"), msg.optJSONObject("hostControl"))
                val feedback = msg.optString("message", "").takeIf { it.isNotBlank() }
                if (feedback != null) updateState { copy(remoteFeedback = feedback) }
            }
            "ended" -> {
                ended.set(true)
                connected.set(false)
                locked.set(false)
                updateState {
                    copy(
                        connected = false,
                        locked = false,
                        statusTitle = "广播已结束",
                        statusDetail = msg.optString("message", "主机已停止广播")
                    )
                }
            }
        }
    }

    private fun JSONObject.optBoolDual(camel: String, pascal: String, default: Boolean): Boolean = when {
        has(camel) && !isNull(camel) -> optBoolean(camel, default)
        has(pascal) && !isNull(pascal) -> optBoolean(pascal, default)
        else -> default
    }

    private fun JSONObject.optDoubleDual(camel: String, pascal: String, default: Double): Double {
        val raw = when {
            has(camel) && !isNull(camel) -> optDouble(camel, default)
            has(pascal) && !isNull(pascal) -> optDouble(pascal, default)
            else -> default
        }
        return if (raw.isFinite()) raw else default
    }

    private fun JSONObject.optLongDual(camel: String, pascal: String, default: Long): Long = when {
        has(camel) && !isNull(camel) -> optLong(camel, default)
        has(pascal) && !isNull(pascal) -> optLong(pascal, default)
        else -> default
    }

    private fun updateFromMetadata(np: JSONObject?, hc: JSONObject?) {
        var nextTitle = uiState.songTitle
        var nextArtist = uiState.songArtist
        var nextAlbum = uiState.songAlbum
        var nextPlaying = uiState.hostPlaying
        var nextHasSession = uiState.hostHasSession
        var nextCanPlay = uiState.canPlay
        var nextCanPause = uiState.canPause
        var nextCanPrevious = uiState.canPrevious
        var nextCanNext = uiState.canNext
        var nextPositionSeconds = uiState.positionSeconds
        var nextDurationSeconds = uiState.durationSeconds
        var nextPositionAvailable = uiState.positionAvailable
        var nextCanSeek = uiState.canSeek
        var nextPositionUpdatedAtUnixMs = uiState.positionUpdatedAtUnixMs
        var coverRev: String? = lastCoverRevision

        if (np != null) {
            val rawTitle = np.optString("title", np.optString("Title", ""))
            val rawArtist = np.optString("artist", np.optString("Artist", ""))
            val rawAlbum = np.optString("album", np.optString("Album", ""))
            nextTitle = if (rawTitle.isNotBlank()) rawTitle else "系统声音"
            nextArtist = if (rawArtist.isNotBlank()) rawArtist else "等待媒体信息"
            nextAlbum = rawAlbum
            nextPlaying = np.optBoolDual("playing", "Playing", false)
            nextHasSession = np.optBoolDual("hasSession", "HasSession", false)
            nextCanPlay = np.optBoolDual("canPlay", "CanPlay", true)
            nextCanPause = np.optBoolDual("canPause", "CanPause", true)
            nextCanPrevious = np.optBoolDual("canPrevious", "CanPrevious", true)
            nextCanNext = np.optBoolDual("canNext", "CanNext", true)
            nextDurationSeconds = np.optDoubleDual("durationSeconds", "DurationSeconds", 0.0).coerceAtLeast(0.0)
            val rawPos = np.optDoubleDual("positionSeconds", "PositionSeconds", 0.0).coerceAtLeast(0.0)
            nextPositionSeconds = if (nextDurationSeconds > 0.0) rawPos.coerceAtMost(nextDurationSeconds) else rawPos
            nextPositionAvailable = np.optBoolDual("positionAvailable", "PositionAvailable", false) && nextDurationSeconds > 0.0
            nextCanSeek = np.optBoolDual("canSeek", "CanSeek", false)
            val rawUpdatedAt = np.optLongDual("positionUpdatedAtUnixMs", "PositionUpdatedAtUnixMs", 0L)
            nextPositionUpdatedAtUnixMs = when {
                rawUpdatedAt > 0L -> rawUpdatedAt
                nextPositionAvailable -> System.currentTimeMillis()
                else -> 0L
            }
            val rev = np.optString("coverRevision", np.optString("CoverRevision", "")).takeIf { it.isNotBlank() && it != "null" }
            coverRev = rev
        }

        var nextRemoteEnabled = uiState.remoteEnabled
        var nextVolAvailable = uiState.volumeAvailable
        var nextVolLevel = uiState.volumeLevel
        var nextVolMuted = uiState.volumeMuted
        if (hc != null) {
            nextRemoteEnabled = hc.optBoolDual("enabled", "Enabled", false)
            val vol = hc.optJSONObject("volume") ?: hc.optJSONObject("Volume")
            if (vol != null) {
                nextVolAvailable = vol.optBoolDual("available", "Available", false)
                nextVolLevel = vol.optDoubleDual("level", "Level", 0.5).toFloat().coerceIn(0f, 1f)
                nextVolMuted = vol.optBoolDual("muted", "Muted", false)
            }
        }

        val revChanged = coverRev != lastCoverRevision
        lastCoverRevision = coverRev
        updateState {
            copy(
                syncEnabled = this@NativeTimelinePlayer.syncEnabled.get(),
                targetMs = this@NativeTimelinePlayer.targetMs,
                songTitle = nextTitle,
                songArtist = nextArtist,
                songAlbum = nextAlbum,
                hostPlaying = nextPlaying,
                hostHasSession = nextHasSession,
                canPlay = nextCanPlay,
                canPause = nextCanPause,
                canPrevious = nextCanPrevious,
                canNext = nextCanNext,
                positionSeconds = nextPositionSeconds,
                durationSeconds = nextDurationSeconds,
                positionAvailable = nextPositionAvailable,
                canSeek = nextCanSeek,
                positionUpdatedAtUnixMs = nextPositionUpdatedAtUnixMs,
                remoteEnabled = nextRemoteEnabled,
                volumeAvailable = nextVolAvailable,
                volumeLevel = nextVolLevel,
                volumeMuted = nextVolMuted,
                coverBitmap = if (coverRev == null) null else coverBitmap
            )
        }
        if (revChanged && coverRev != null) fetchCoverAsync(coverRev)
    }

    private fun fetchCoverAsync(revision: String) {
        Thread {
            runCatching {
                val builder = Request.Builder()
                    .url("http://${room.host}:${room.port}/cover/$revision")
                val auth = coverToken ?: token.takeIf { it.isNotBlank() }
                if (auth != null) {
                    builder.header("Authorization", "Bearer $auth")
                }
                val req = builder.build()
                httpClient.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use
                    val bytes = resp.body?.bytes() ?: return@use
                    val bmp = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return@use
                    if (lastCoverRevision == revision && !stopped.get()) {
                        updateState { copy(coverBitmap = bmp) }
                    }
                }
            }
        }.start()
    }

    private fun sendSyncReport(playing: Boolean) {
        val sock = activeSocket ?: return
        val best = clock.best
        val outLat = outputLatencyMs
        val hw = hwOffsetMs.get()
        val naturalMs = if (playing && best != null && outLat > 0) {
            outLat + hw + best.rttMs / 2.0 + timelineStartMs.get()
        } else 0.0
        val payload = JSONObject().apply {
            put("type", "sync-report")
            put("data", JSONObject().apply {
                put("playing", playing && naturalMs > 0)
                put("naturalMs", naturalMs)
                put("uncertaintyMs", best?.rttMs?.div(2.0) ?: 5.0)
                put("outputLatencyMs", outLat)
                put("hardwareCorrectionMs", hw)
                if (best != null) {
                    put("clockRttMs", best.rttMs)
                    put("clockUncertaintyMs", best.rttMs / 2.0)
                }
                alignmentErrorMs?.let { put("alignmentErrorMs", it) }
                put("compensationOwner", "native-timeline-android")
            })
        }
        sock.send(payload.toString())
    }

    private fun runAudioLoop() {
        runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO) }
        val sampleRate = 48000
        val chunkFrames = 480 // 10ms per write
        val minBuf = AudioTrack.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        val trackBufBytes = maxOf(minBuf, chunkFrames * 4 * 4)
        val maxQueuedFrames = maxOf(trackBufBytes / 4 + 4800, 9600).toLong()

        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val format = AudioFormat.Builder()
            .setSampleRate(sampleRate)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
            .build()

        val pcmOut = ShortArray(chunkFrames * 2)
        val audioTimestamp = AudioTimestamp()

        while (!stopped.get()) {
            var track: AudioTrack? = null
            var shouldRetry = false
            try {
                val builder = AudioTrack.Builder()
                    .setAudioAttributes(attrs)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(trackBufBytes)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                }
                val activeTrack = builder.build()
                track = activeTrack

                var writtenFrames = 0L
                var estimatedLatMs = (trackBufBytes / 4.0) / 48.0
                var cursor = Double.NaN
                var waitStartNs = 0L
                var uiTick = 0
                locked.set(false)
                alignmentErrorMs = null

                activeTrack.play()
                while (!stopped.get()) {
                    if (activeTrack.getTimestamp(audioTimestamp)) {
                        val pos = audioTimestamp.framePosition
                        val ageNs = System.nanoTime() - audioTimestamp.nanoTime
                        if (pos > 0L && ageNs in 0L..500_000_000L) {
                            val estPlayPos = pos + (ageNs * sampleRate) / 1_000_000_000L
                            val queuedFrames = (writtenFrames - estPlayPos).coerceIn(480L, maxQueuedFrames)
                            val measuredMs = queuedFrames / 48.0
                            estimatedLatMs = estimatedLatMs * 0.8 + measuredMs * 0.2
                        }
                    }
                    outputLatencyMs = estimatedLatMs

                    val serverNow = clock.serverNowMs(localNowMs())
                    val isPaused = paused.get()
                    val isConn = connected.get()
                    val framesRx = receivedFrames.get()

                    if (!isConn || isPaused || serverNow == null || framesRx < 3) {
                        Arrays.fill(pcmOut, 0.toShort())
                        cursor = Double.NaN
                        locked.set(false)
                        waitStartNs = 0L
                        alignmentErrorMs = null
                        if (isConn && !isPaused && uiTick++ % 25 == 0) {
                            updateState {
                                copy(
                                    locked = false,
                                    outputLatencyMs = estimatedLatMs,
                                    alignmentErrorMs = null,
                                    statusTitle = "同步中",
                                    statusDetail = if (serverNow == null) "正在校时…" else "正在缓冲…"
                                )
                            }
                        }
                    } else {
                        val effectiveTarget = if (syncEnabled.get()) playoutTargetMs else 120.0
                        val hw = hwOffsetMs.get()
                        val desired = (serverNow + estimatedLatMs + hw - timelineStartMs.get() - effectiveTarget) * 48.0

                        if (!locked.get()) {
                            if (waitStartNs == 0L) waitStartNs = System.nanoTime()
                            val readySample = buffer.hasSample(floor(desired).toLong())
                            val timedOut = System.nanoTime() - waitStartNs >= 5_000_000_000L
                            if (!readySample && !timedOut) {
                                Arrays.fill(pcmOut, 0.toShort())
                                if (uiTick++ % 20 == 0) {
                                    updateState {
                                        copy(
                                            locked = false,
                                            outputLatencyMs = estimatedLatMs,
                                            statusTitle = "同步中",
                                            statusDetail = "对齐目标延迟 ${effectiveTarget.roundToLong()} ms…"
                                        )
                                    }
                                }
                            } else {
                                cursor = desired
                                locked.set(true)
                                cursor = buffer.read(cursor, 1.0, pcmOut, chunkFrames)
                                val fade = min(chunkFrames, 240)
                                for (i in 0 until fade) {
                                    val g = i.toFloat() / fade
                                    pcmOut[i * 2] = (pcmOut[i * 2] * g).toInt().toShort()
                                    pcmOut[i * 2 + 1] = (pcmOut[i * 2 + 1] * g).toInt().toShort()
                                }
                                alignmentErrorMs = 0.0
                                updateState {
                                    copy(
                                        locked = true,
                                        outputLatencyMs = estimatedLatMs,
                                        alignmentErrorMs = 0.0,
                                        statusTitle = "已同步收听",
                                        statusDetail = "已锁定同步 · 后台保活中"
                                    )
                                }
                            }
                        } else {
                            val snap = abs(desired - cursor) > 48000.0 * 0.15
                            val step = if (snap) {
                                cursor = desired
                                1.0
                            } else {
                                1.0 + ((desired - cursor) / 24000.0).coerceIn(-0.015, 0.015)
                            }
                            val errMs = (cursor - desired) / 48.0
                            cursor = buffer.read(cursor, step, pcmOut, chunkFrames)
                            if (snap) {
                                val fade = min(chunkFrames, 240)
                                for (i in 0 until fade) {
                                    val g = i.toFloat() / fade
                                    pcmOut[i * 2] = (pcmOut[i * 2] * g).toInt().toShort()
                                    pcmOut[i * 2 + 1] = (pcmOut[i * 2 + 1] * g).toInt().toShort()
                                }
                            }
                            alignmentErrorMs = errMs
                            if (uiTick++ % 25 == 0) {
                                updateState {
                                    copy(
                                        locked = true,
                                        outputLatencyMs = estimatedLatMs,
                                        alignmentErrorMs = errMs,
                                        statusTitle = "已同步收听",
                                        statusDetail = String.format("已同步 · 偏差 %+.1f ms · 目标 %.0f ms", errMs, effectiveTarget)
                                    )
                                }
                            }
                        }
                    }

                    val written = activeTrack.write(pcmOut, 0, pcmOut.size)
                    if (written < 0) {
                        shouldRetry = true
                        break
                    }
                    if (written > 0) writtenFrames += written / 2
                }
            } catch (_: Throwable) {
                shouldRetry = !stopped.get()
            } finally {
                locked.set(false)
                track?.let {
                    runCatching { it.stop() }
                    runCatching { it.release() }
                }
            }
            if (shouldRetry && !stopped.get()) {
                try { Thread.sleep(300) } catch (_: InterruptedException) { break }
            }
        }
    }
}

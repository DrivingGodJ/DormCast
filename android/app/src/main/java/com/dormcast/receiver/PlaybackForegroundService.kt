package com.dormcast.receiver

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.media.app.NotificationCompat.MediaStyle

class PlaybackForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "dormcast_playback"
        const val NOTIFICATION_ID = 1001

        const val ACTION_CONNECT = "com.dormcast.receiver.ACTION_CONNECT"
        const val ACTION_TOGGLE = "com.dormcast.receiver.ACTION_TOGGLE"
        const val ACTION_DISCONNECT = "com.dormcast.receiver.ACTION_DISCONNECT"
        const val ACTION_RECONNECT = "com.dormcast.receiver.ACTION_RECONNECT"
        const val ACTION_CONTROL = "com.dormcast.receiver.ACTION_CONTROL"
        const val ACTION_HW_OFFSET = "com.dormcast.receiver.ACTION_HW_OFFSET"
        const val ACTION_STOP = "com.dormcast.receiver.ACTION_STOP"

        const val EXTRA_ROOM_ID = "room_id"
        const val EXTRA_ROOM_NAME = "room_name"
        const val EXTRA_JOIN_URL = "join_url"
        const val EXTRA_HOST = "host"
        const val EXTRA_PORT = "port"
        const val EXTRA_CTRL_ACTION = "ctrl_action"
        const val EXTRA_CTRL_LEVEL = "ctrl_level"
        const val EXTRA_CTRL_MUTED = "ctrl_muted"
        const val EXTRA_CTRL_POSITION = "ctrl_position"
        const val EXTRA_HW_DELTA = "hw_delta"

        @Volatile
        private var latestState: PlayerUiState? = null
        @Volatile
        private var stateListener: ((PlayerUiState) -> Unit)? = null
        private val mainHandler = Handler(Looper.getMainLooper())

        fun currentState(): PlayerUiState? = latestState

        fun setStateListener(listener: ((PlayerUiState) -> Unit)?) {
            stateListener = listener
            val snap = latestState
            if (listener != null && snap != null) {
                mainHandler.post { listener(snap) }
            }
        }
    }

    private lateinit var mediaSession: MediaSessionCompat
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var audioManager: AudioManager? = null
    private var focusRequest: AudioFocusRequest? = null
    private var player: NativeTimelinePlayer? = null
    private var currentRoomId: String? = null
    private var lastNotifyAt = 0L

    override fun onCreate() {
        super.onCreate()
        createChannel()
        audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        mediaSession = MediaSessionCompat(this, "DormCastReceiver").apply {
            setCallback(object : MediaSessionCompat.Callback() {
                override fun onPlay() { player?.setPaused(false) }
                override fun onPause() { player?.setPaused(true) }
                override fun onStop() { disconnectAndStop() }
                override fun onSeekTo(pos: Long) {
                    val state = player?.currentState() ?: return
                    if (!state.canRemoteSeek()) return
                    val targetSec = (pos.coerceAtLeast(0L) / 1000.0).coerceIn(0.0, state.durationSeconds)
                    player?.sendControl("seek", position = targetSec)
                }
            })
            isActive = true
        }
        acquireLocks()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_CONNECT -> {
                val id = intent.getStringExtra(EXTRA_ROOM_ID) ?: return START_NOT_STICKY
                val name = intent.getStringExtra(EXTRA_ROOM_NAME) ?: id
                val url = intent.getStringExtra(EXTRA_JOIN_URL) ?: return START_NOT_STICKY
                val host = intent.getStringExtra(EXTRA_HOST) ?: return START_NOT_STICKY
                val port = intent.getIntExtra(EXTRA_PORT, 8080)
                val room = SavedRoom(id, name, url, host, port, System.currentTimeMillis())

                promoteForeground(
                    PlayerUiState(
                        roomName = name,
                        hostLabel = "$host:$port",
                        songTitle = name,
                        songArtist = "正在连接…",
                        statusTitle = "正在连接"
                    )
                )

                if (player == null || currentRoomId != id) {
                    player?.stop()
                    currentRoomId = id
                    requestAudioFocus()
                    player = NativeTimelinePlayer(this, room) { nextState ->
                        publishState(nextState)
                    }.also { it.start() }
                } else {
                    player?.currentState()?.let { publishState(it) }
                }
                return START_STICKY
            }
            ACTION_TOGGLE -> {
                player?.let { p -> p.setPaused(!p.currentState().paused) }
                return START_STICKY
            }
            ACTION_RECONNECT -> {
                player?.reconnectNow()
                return START_STICKY
            }
            ACTION_HW_OFFSET -> {
                val delta = intent.getIntExtra(EXTRA_HW_DELTA, 0)
                if (delta != 0) player?.adjustHardwareOffset(delta)
                return START_STICKY
            }
            ACTION_CONTROL -> {
                val act = intent.getStringExtra(EXTRA_CTRL_ACTION) ?: return START_STICKY
                val level = if (intent.hasExtra(EXTRA_CTRL_LEVEL)) intent.getFloatExtra(EXTRA_CTRL_LEVEL, 0.5f) else null
                val muted = if (intent.hasExtra(EXTRA_CTRL_MUTED)) intent.getBooleanExtra(EXTRA_CTRL_MUTED, false) else null
                val position = if (intent.hasExtra(EXTRA_CTRL_POSITION)) {
                    intent.getDoubleExtra(EXTRA_CTRL_POSITION, Double.NaN).takeIf { it.isFinite() }
                } else null
                player?.sendControl(act, level = level, muted = muted, position = position)
                return START_STICKY
            }
            ACTION_DISCONNECT, ACTION_STOP -> {
                disconnectAndStop()
                return START_NOT_STICKY
            }
        }
        return START_STICKY
    }

    private fun disconnectAndStop() {
        player?.stop()
        player = null
        currentRoomId = null
        latestState = null
        stateListener?.let { l ->
            mainHandler.post { l(PlayerUiState()) }
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun publishState(state: PlayerUiState) {
        latestState = state
        mainHandler.post {
            stateListener?.invoke(state)
            val now = System.currentTimeMillis()
            if (now - lastNotifyAt >= 350L || state.coverBitmap != null) {
                lastNotifyAt = now
                updateSessionAndNotification(state)
            }
        }
    }

    private fun promoteForeground(initialState: PlayerUiState) {
        latestState = initialState
        val notification = buildNotification(initialState)
        val fgType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
        } else {
            0
        }
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, fgType)
        updateSessionMetadata(initialState)
    }

    private fun updateSessionAndNotification(state: PlayerUiState) {
        updateSessionMetadata(state)
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(NOTIFICATION_ID, buildNotification(state))
    }

    private fun updateSessionMetadata(state: PlayerUiState) {
        val activePlaying = state.connected && !state.paused && state.locked
        val hasTimeline = state.positionAvailable && state.durationSeconds > 0.0
        val durationMs = if (hasTimeline) (state.durationSeconds * 1000.0).toLong().coerceAtLeast(0L) else -1L
        val meta = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, state.songTitle)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, state.songArtist)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, state.songAlbum)
            .apply {
                if (hasTimeline && durationMs > 0L) {
                    putLong(MediaMetadataCompat.METADATA_KEY_DURATION, durationMs)
                }
                state.coverBitmap?.let { putBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART, it) }
            }
            .build()
        mediaSession.setMetadata(meta)

        val pbState = if (activePlaying) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED
        var actions = PlaybackStateCompat.ACTION_PLAY or PlaybackStateCompat.ACTION_PAUSE or PlaybackStateCompat.ACTION_PLAY_PAUSE or PlaybackStateCompat.ACTION_STOP
        if (state.canRemoteSeek()) {
            actions = actions or PlaybackStateCompat.ACTION_SEEK_TO
        }
        val positionMs = if (hasTimeline && durationMs > 0L) {
            (state.interpolatedPositionSeconds() * 1000.0).toLong().coerceIn(0L, durationMs)
        } else {
            PlaybackStateCompat.PLAYBACK_POSITION_UNKNOWN
        }
        val playbackSpeed = when {
            !activePlaying -> 0f
            hasTimeline && !state.hostPlaying -> 0f
            else -> 1f
        }
        mediaSession.setPlaybackState(
            PlaybackStateCompat.Builder()
                .setActions(actions)
                .setState(pbState, positionMs, playbackSpeed)
                .build()
        )
    }

    private fun buildNotification(state: PlayerUiState): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val toggleIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, PlaybackForegroundService::class.java).setAction(ACTION_TOGGLE),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val stopIntent = PendingIntent.getService(
            this,
            2,
            Intent(this, PlaybackForegroundService::class.java).setAction(ACTION_DISCONNECT),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val isPlaying = state.connected && !state.paused
        val toggleLabel = if (isPlaying) "暂停" else "播放"
        val toggleIcon = if (isPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
        val sub = when {
            state.paused -> "宿舍之音 · 已暂停"
            state.locked -> "宿舍之音 · 已同步"
            state.connected -> "宿舍之音 · 同步中"
            else -> "宿舍之音 · ${state.statusTitle}"
        }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_dormcast_stat)
            .setContentTitle(state.songTitle)
            .setContentText(state.songArtist)
            .setSubText(sub)
            .setLargeIcon(state.coverBitmap as Bitmap?)
            .setContentIntent(openIntent)
            .setOngoing(isPlaying)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .addAction(toggleIcon, toggleLabel, toggleIntent)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "断开", stopIntent)
            .setStyle(
                MediaStyle()
                    .setMediaSession(mediaSession.sessionToken)
                    .setShowActionsInCompactView(0, 1)
            )
            .build()
    }

    override fun onDestroy() {
        player?.stop()
        player = null
        abandonAudioFocus()
        releaseLocks()
        mediaSession.isActive = false
        mediaSession.release()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "宿舍之音后台播放",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "保持局域网音乐广播在息屏与后台稳定运行"
                setShowBadge(false)
            }
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(channel)
        }
    }

    private fun requestAudioFocus() {
        val manager = audioManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (focusRequest == null) {
                focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                            .build()
                    )
                    .setAcceptsDelayedFocusGain(true)
                    .setOnAudioFocusChangeListener { }
                    .build()
            }
            focusRequest?.let { manager.requestAudioFocus(it) }
        }
    }

    private fun abandonAudioFocus() {
        val manager = audioManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { manager.abandonAudioFocusRequest(it) }
        }
    }

    private fun acquireLocks() {
        runCatching {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "DormCast::PlaybackWakeLock").apply {
                setReferenceCounted(false)
                acquire(12 * 60 * 60 * 1000L)
            }
        }
        runCatching {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wifi.createWifiLock(mode, "DormCast::PlaybackWifiLock").apply {
                setReferenceCounted(false)
                acquire()
            }
        }
    }

    private fun releaseLocks() {
        wakeLock?.let { if (it.isHeld) runCatching { it.release() } }
        wakeLock = null
        wifiLock?.let { if (it.isHeld) runCatching { it.release() } }
        wifiLock = null
    }
}

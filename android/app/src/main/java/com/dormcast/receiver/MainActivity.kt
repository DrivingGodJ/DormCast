package com.dormcast.receiver

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.SeekBar
import android.widget.TextView
import android.widget.Toast
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import kotlin.math.roundToInt

class MainActivity : AppCompatActivity() {

    private lateinit var homeContainer: View
    private lateinit var playerContainer: View
    private lateinit var inputJoinUrl: EditText
    private lateinit var discoveredList: LinearLayout
    private lateinit var discoveredHint: TextView
    private lateinit var txtCurrentRoom: TextView
    private lateinit var btnBatteryOptimize: Button

    // Native timeline player views
    private lateinit var txtSyncStatusTitle: TextView
    private lateinit var imgCover: ImageView
    private lateinit var txtSongTitle: TextView
    private lateinit var txtSongArtist: TextView
    private lateinit var txtSongAlbum: TextView
    private lateinit var txtSyncDetail: TextView
    private lateinit var btnLocalToggle: Button
    private lateinit var txtMetricsLine: TextView
    private lateinit var txtHwOffset: TextView
    private lateinit var txtHostElapsed: TextView
    private lateinit var seekHostProgress: SeekBar
    private lateinit var txtHostDuration: TextView
    private lateinit var btnHostPrev: Button
    private lateinit var btnHostPlayPause: Button
    private lateinit var btnHostNext: Button
    private lateinit var btnHostMute: Button
    private lateinit var seekHostVolume: SeekBar
    private lateinit var txtHostVolume: TextView
    private lateinit var txtRemoteFeedback: TextView

    private lateinit var discovery: LanDiscovery
    private var discoveredHosts: List<DiscoveredHost> = emptyList()
    private var volumeDragging = false
    private var seekDragging = false
    private var pendingSeekTargetSec: Double? = null
    private var lastSeekAtMs: Long = 0L
    private var latestUiState: PlayerUiState? = null
    private val uiHandler = Handler(Looper.getMainLooper())
    private val progressTicker = object : Runnable {
        override fun run() {
            val s = latestUiState
            if (s != null && s.connected && s.positionAvailable && s.durationSeconds > 0.0 && s.hostPlaying && !seekDragging) {
                updateProgressUi()
            }
            uiHandler.postDelayed(this, 500L)
        }
    }

    private val scanLauncher = registerForActivityResult(ScanContract()) { result ->
        val raw = result.contents ?: return@registerForActivityResult
        handleJoinUrlInput(raw)
    }

    private val notifPermLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        homeContainer = findViewById(R.id.homeContainer)
        playerContainer = findViewById(R.id.playerContainer)
        inputJoinUrl = findViewById(R.id.inputJoinUrl)
        discoveredList = findViewById(R.id.discoveredList)
        discoveredHint = findViewById(R.id.discoveredHint)
        txtCurrentRoom = findViewById(R.id.txtCurrentRoom)
        btnBatteryOptimize = findViewById(R.id.btnBatteryOptimize)

        txtSyncStatusTitle = findViewById(R.id.txtSyncStatusTitle)
        imgCover = findViewById(R.id.imgCover)
        txtSongTitle = findViewById(R.id.txtSongTitle)
        txtSongArtist = findViewById(R.id.txtSongArtist)
        txtSongAlbum = findViewById(R.id.txtSongAlbum)
        txtSyncDetail = findViewById(R.id.txtSyncDetail)
        btnLocalToggle = findViewById(R.id.btnLocalToggle)
        txtMetricsLine = findViewById(R.id.txtMetricsLine)
        txtHwOffset = findViewById(R.id.txtHwOffset)
        txtHostElapsed = findViewById(R.id.txtHostElapsed)
        seekHostProgress = findViewById(R.id.seekHostProgress)
        txtHostDuration = findViewById(R.id.txtHostDuration)
        btnHostPrev = findViewById(R.id.btnHostPrev)
        btnHostPlayPause = findViewById(R.id.btnHostPlayPause)
        btnHostNext = findViewById(R.id.btnHostNext)
        btnHostMute = findViewById(R.id.btnHostMute)
        seekHostVolume = findViewById(R.id.seekHostVolume)
        txtHostVolume = findViewById(R.id.txtHostVolume)
        txtRemoteFeedback = findViewById(R.id.txtRemoteFeedback)

        requestNotificationPermissionIfNeeded()

        findViewById<Button>(R.id.btnScanQr).setOnClickListener { launchQrScanner() }
        findViewById<Button>(R.id.btnConnectUrl).setOnClickListener {
            handleJoinUrlInput(inputJoinUrl.text.toString())
        }
        findViewById<Button>(R.id.btnRefreshLan).setOnClickListener { refreshLanDiscovery() }
        findViewById<Button>(R.id.btnBackRooms).setOnClickListener { leaveRoomToHome() }
        findViewById<Button>(R.id.btnReloadPage).setOnClickListener {
            startService(Intent(this, PlaybackForegroundService::class.java).setAction(PlaybackForegroundService.ACTION_RECONNECT))
        }
        btnLocalToggle.setOnClickListener {
            startService(Intent(this, PlaybackForegroundService::class.java).setAction(PlaybackForegroundService.ACTION_TOGGLE))
        }
        findViewById<Button>(R.id.btnHwMinus).setOnClickListener { adjustHardwareOffset(-10) }
        findViewById<Button>(R.id.btnHwPlus).setOnClickListener { adjustHardwareOffset(10) }
        btnHostPrev.setOnClickListener {
            val s = latestUiState ?: return@setOnClickListener
            if (!s.connected || !s.remoteEnabled || (s.hostHasSession && !s.canPrevious)) return@setOnClickListener
            sendHostControl("previous")
        }
        btnHostPlayPause.setOnClickListener {
            val s = latestUiState ?: return@setOnClickListener
            if (!s.connected || !s.remoteEnabled) return@setOnClickListener
            if (s.hostHasSession && !s.canPlay && !s.canPause) return@setOnClickListener
            val action = when {
                !s.hostHasSession -> "toggle"
                s.hostPlaying -> "pause"
                else -> "play"
            }
            sendHostControl(action)
        }
        btnHostNext.setOnClickListener {
            val s = latestUiState ?: return@setOnClickListener
            if (!s.connected || !s.remoteEnabled || (s.hostHasSession && !s.canNext)) return@setOnClickListener
            sendHostControl("next")
        }
        seekHostProgress.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                if (fromUser) {
                    val s = latestUiState ?: return
                    if (s.durationSeconds > 0.0) {
                        val targetSec = (progress / 1000.0) * s.durationSeconds
                        pendingSeekTargetSec = targetSec
                        txtHostElapsed.text = formatTime(targetSec)
                    }
                }
            }
            override fun onStartTrackingTouch(seekBar: SeekBar?) {
                if (latestUiState?.canRemoteSeek() == true) {
                    seekDragging = true
                }
            }
            override fun onStopTrackingTouch(seekBar: SeekBar?) {
                seekDragging = false
                val s = latestUiState
                val rawTarget = pendingSeekTargetSec
                    ?: if (s != null && s.durationSeconds > 0.0) {
                        ((seekBar?.progress ?: 0) / 1000.0) * s.durationSeconds
                    } else null
                pendingSeekTargetSec = null
                if (s != null && s.canRemoteSeek() && rawTarget != null && rawTarget.isFinite()) {
                    val clamped = rawTarget.coerceIn(0.0, s.durationSeconds)
                    val nowMs = System.currentTimeMillis()
                    lastSeekAtMs = nowMs
                    latestUiState = s.copy(positionSeconds = clamped, positionUpdatedAtUnixMs = nowMs)
                    sendHostControl("seek", position = clamped)
                }
                updateProgressUi()
            }
        })
        btnHostMute.setOnClickListener {
            val s = latestUiState ?: return@setOnClickListener
            if (!s.connected || !s.remoteEnabled) return@setOnClickListener
            val nextMuted = !s.volumeMuted
            sendHostControl("mute", muted = nextMuted)
        }
        seekHostVolume.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                if (fromUser) {
                    val s = latestUiState ?: return
                    if (!s.connected || !s.remoteEnabled) return
                    txtHostVolume.text = "$progress%"
                    sendHostControl("volume", level = progress / 100f)
                }
            }
            override fun onStartTrackingTouch(seekBar: SeekBar?) { volumeDragging = true }
            override fun onStopTrackingTouch(seekBar: SeekBar?) { volumeDragging = false }
        })

        btnBatteryOptimize.setOnClickListener { requestIgnoreBatteryOptimization() }

        inputJoinUrl.isSaveEnabled = false
        discovery = LanDiscovery(this) { hosts ->
            discoveredHosts = hosts
            renderDiscoveredHosts()
        }

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (playerContainer.visibility == View.VISIBLE) {
                    leaveRoomToHome()
                } else {
                    isEnabled = false
                    onBackPressedDispatcher.onBackPressed()
                }
            }
        })

        PlaybackForegroundService.currentState()?.let { active ->
            if (active.connected || active.hostLabel.isNotBlank()) {
                homeContainer.visibility = View.GONE
                playerContainer.visibility = View.VISIBLE
                renderPlayerState(active)
            }
        }

        refreshLanDiscovery()
    }

    override fun onResume() {
        super.onResume()
        updateBatteryButtonState()
        PlaybackForegroundService.setStateListener { state -> renderPlayerState(state) }
        uiHandler.removeCallbacks(progressTicker)
        uiHandler.postDelayed(progressTicker, 500L)
        if (homeContainer.visibility == View.VISIBLE) {
            discovery.start()
        }
    }

    override fun onPause() {
        super.onPause()
        uiHandler.removeCallbacks(progressTicker)
        PlaybackForegroundService.setStateListener(null)
        if (homeContainer.visibility == View.VISIBLE) {
            discovery.stop()
        }
    }

    override fun onDestroy() {
        uiHandler.removeCallbacks(progressTicker)
        PlaybackForegroundService.setStateListener(null)
        discovery.stop()
        super.onDestroy()
    }

    private fun launchQrScanner() {
        val options = ScanOptions().apply {
            setDesiredBarcodeFormats(ScanOptions.QR_CODE)
            setPrompt("扫描电脑端「宿舍之音」二维码")
            setBeepEnabled(false)
            setOrientationLocked(true)
        }
        scanLauncher.launch(options)
    }

    private fun handleJoinUrlInput(raw: String) {
        val room = RoomStore.parseJoinUrl(raw)
        if (room == null) {
            Toast.makeText(this, "地址无效，请输入 IP:端口 或完整链接", Toast.LENGTH_SHORT).show()
            return
        }
        inputJoinUrl.setText("")
        openRoom(room)
    }

    private fun openRoom(room: SavedRoom) {
        discovery.stop()
        homeContainer.visibility = View.GONE
        playerContainer.visibility = View.VISIBLE
        txtCurrentRoom.text = "${room.name} (${room.host}:${room.port})"

        val intent = Intent(this, PlaybackForegroundService::class.java).apply {
            action = PlaybackForegroundService.ACTION_CONNECT
            putExtra(PlaybackForegroundService.EXTRA_ROOM_ID, room.id)
            putExtra(PlaybackForegroundService.EXTRA_ROOM_NAME, room.name)
            putExtra(PlaybackForegroundService.EXTRA_JOIN_URL, room.joinUrl)
            putExtra(PlaybackForegroundService.EXTRA_HOST, room.host)
            putExtra(PlaybackForegroundService.EXTRA_PORT, room.port)
        }
        ContextCompat.startForegroundService(this, intent)
    }

    private fun leaveRoomToHome() {
        startService(Intent(this, PlaybackForegroundService::class.java).setAction(PlaybackForegroundService.ACTION_DISCONNECT))
        playerContainer.visibility = View.GONE
        homeContainer.visibility = View.VISIBLE
        refreshLanDiscovery()
    }

    private fun adjustHardwareOffset(delta: Int) {
        startService(Intent(this, PlaybackForegroundService::class.java).apply {
            action = PlaybackForegroundService.ACTION_HW_OFFSET
            putExtra(PlaybackForegroundService.EXTRA_HW_DELTA, delta)
        })
    }

    private fun sendHostControl(
        action: String,
        level: Float? = null,
        muted: Boolean? = null,
        position: Double? = null
    ) {
        startService(Intent(this, PlaybackForegroundService::class.java).apply {
            this.action = PlaybackForegroundService.ACTION_CONTROL
            putExtra(PlaybackForegroundService.EXTRA_CTRL_ACTION, action)
            if (level != null) putExtra(PlaybackForegroundService.EXTRA_CTRL_LEVEL, level)
            if (muted != null) putExtra(PlaybackForegroundService.EXTRA_CTRL_MUTED, muted)
            if (position != null && position.isFinite()) putExtra(PlaybackForegroundService.EXTRA_CTRL_POSITION, position)
        })
    }

    private fun applyControlEnabled(view: View, enabled: Boolean) {
        view.isEnabled = enabled
        view.alpha = if (enabled) 1f else 0.42f
    }

    private fun formatTime(seconds: Double): String {
        if (!seconds.isFinite() || seconds < 0.0) return "--:--"
        val total = seconds.toLong()
        val h = total / 3600L
        val m = (total % 3600L) / 60L
        val s = total % 60L
        return if (h > 0L) String.format("%d:%02d:%02d", h, m, s) else String.format("%02d:%02d", m, s)
    }

    private fun updateProgressUi() {
        val state = latestUiState
        if (state == null || !state.connected || !state.positionAvailable || state.durationSeconds <= 0.0) {
            if (!seekDragging) {
                seekHostProgress.progress = 0
                txtHostElapsed.text = "--:--"
            }
            txtHostDuration.text = "--:--"
            return
        }
        txtHostDuration.text = formatTime(state.durationSeconds)
        if (!seekDragging) {
            val pos = state.interpolatedPositionSeconds()
            val progress = ((pos / state.durationSeconds) * 1000.0).roundToInt().coerceIn(0, 1000)
            seekHostProgress.progress = progress
            txtHostElapsed.text = formatTime(pos)
        }
    }

    private fun renderPlayerState(rawState: PlayerUiState) {
        val prev = latestUiState
        val nowMs = System.currentTimeMillis()
        val state = if (
            prev != null &&
            nowMs - lastSeekAtMs < 900L &&
            rawState.positionAvailable &&
            rawState.songTitle == prev.songTitle &&
            kotlin.math.abs(rawState.durationSeconds - prev.durationSeconds) < 0.5 &&
            rawState.positionUpdatedAtUnixMs in 1L until (lastSeekAtMs - 200L)
        ) {
            rawState.copy(
                positionSeconds = prev.positionSeconds,
                positionUpdatedAtUnixMs = prev.positionUpdatedAtUnixMs
            )
        } else {
            rawState
        }
        latestUiState = state
        txtCurrentRoom.text = if (state.hostLabel.isNotBlank()) "${state.roomName} (${state.hostLabel})" else state.roomName
        txtSyncStatusTitle.text = state.statusTitle
        txtSongTitle.text = state.songTitle
        txtSongArtist.text = state.songArtist
        txtSongAlbum.text = state.songAlbum
        txtSyncDetail.text = state.statusDetail
        btnLocalToggle.text = if (state.paused) "继续收听" else "暂停收听"
        txtHwOffset.text = "硬件延迟校准：${state.hardwareOffsetMs} ms"

        val targetStr = if (state.syncEnabled) "${state.targetMs.roundToInt()}ms" else "关"
        val rttStr = state.clockRttMs?.let { String.format("%.1fms", it) } ?: "—"
        val bufStr = if (state.outputLatencyMs > 0) String.format("%.0fms", state.outputLatencyMs) else "—"
        val errStr = state.alignmentErrorMs?.let { String.format("%+.1fms", it) } ?: "—"
        txtMetricsLine.text = "目标 $targetStr · RTT $rttStr · 缓冲 $bufStr · 偏差 $errStr"

        if (state.coverBitmap != null) imgCover.setImageBitmap(state.coverBitmap)
        else imgCover.setImageResource(R.mipmap.ic_launcher)

        val remoteOn = state.connected && state.remoteEnabled
        val prevEnabled = remoteOn && (!state.hostHasSession || state.canPrevious)
        val nextEnabled = remoteOn && (!state.hostHasSession || state.canNext)
        val playPauseEnabled = remoteOn && (!state.hostHasSession || state.canPlay || state.canPause)
        val volOn = remoteOn
        val seekEnabled = state.canRemoteSeek()

        applyControlEnabled(btnHostPrev, prevEnabled)
        applyControlEnabled(btnHostPlayPause, playPauseEnabled)
        applyControlEnabled(btnHostNext, nextEnabled)
        applyControlEnabled(btnHostMute, volOn)
        applyControlEnabled(seekHostVolume, volOn)
        applyControlEnabled(seekHostProgress, seekEnabled)

        btnHostPlayPause.text = when {
            !state.hostHasSession -> "播放 / 暂停"
            state.hostPlaying -> "暂停主机"
            else -> "播放主机"
        }

        btnHostMute.text = if (state.volumeMuted) "取消静音" else "静音"
        if (volOn && !volumeDragging) {
            val pct = (state.volumeLevel * 100f).roundToInt().coerceIn(0, 100)
            seekHostVolume.progress = pct
            txtHostVolume.text = if (state.volumeMuted) "静音" else "$pct%"
        } else if (!volOn) {
            txtHostVolume.text = "—"
        }

        updateProgressUi()

        txtRemoteFeedback.text = state.remoteFeedback ?: when {
            !state.connected -> "连接后可远程控制主机"
            !state.remoteEnabled -> "主机未开启远程控制"
            else -> "可远程控制播放、进度与音量"
        }
    }

    private fun refreshLanDiscovery() {
        discoveredHosts = emptyList()
        discoveredList.removeAllViews()
        discoveredHint.text = "正在搜索局域网和 Tailnet 广播…"
        discovery.stop()
        discovery.start()
    }

    private fun renderDiscoveredHosts() {
        discoveredList.removeAllViews()
        if (discoveredHosts.isEmpty()) {
            discoveredHint.text = "正在自动搜索，请检查局域网或 Tailscale 连接"
            return
        }
        discoveredHint.text = "发现 ${discoveredHosts.size} 个广播，点击直接加入"

        for (h in discoveredHosts) {
            val card = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(ContextCompat.getColor(this@MainActivity, R.color.dc_surface))
                setPadding(36, 28, 28, 28)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { bottomMargin = 16 }
                setOnClickListener {
                    openRoom(RoomStore.directRoom(h.displayName, h.hostAddress, h.port))
                }
            }
            val infoCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            infoCol.addView(TextView(this).apply {
                text = h.displayName
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_text))
                textSize = 15f
            })
            infoCol.addView(TextView(this).apply {
                text = "${if (h.tailnet) "Tailnet" else "局域网"} · ${h.hostAddress}:${h.port}"
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_muted))
                textSize = 12f
            })
            card.addView(infoCol)
            card.addView(TextView(this).apply {
                text = "加入"
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_accent))
                textSize = 14f
            })
            discoveredList.addView(card)
        }
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                notifPermLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
    }

    private fun updateBatteryButtonState() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        val ignored = pm.isIgnoringBatteryOptimizations(packageName)
        btnBatteryOptimize.text = if (ignored) {
            "✓ 已开启后台保活白名单"
        } else {
            "开启后台保活白名单"
        }
    }

    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimization() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (pm.isIgnoringBatteryOptimizations(packageName)) {
            Toast.makeText(this, "已开启后台保活白名单", Toast.LENGTH_SHORT).show()
            return
        }
        runCatching {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
        }.onFailure {
            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        }
    }
}

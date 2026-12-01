package com.dormcast.receiver

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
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
    private var latestUiState: PlayerUiState? = null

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
        btnHostPrev.setOnClickListener { sendHostControl("previous") }
        btnHostPlayPause.setOnClickListener {
            val s = latestUiState
            val action = when {
                s?.hostPlaying == true -> "pause"
                s?.hostHasSession == true -> "play"
                else -> "toggle"
            }
            sendHostControl(action)
        }
        btnHostNext.setOnClickListener { sendHostControl("next") }
        btnHostMute.setOnClickListener {
            val nextMuted = !(latestUiState?.volumeMuted ?: false)
            sendHostControl("mute", muted = nextMuted)
        }
        seekHostVolume.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                if (fromUser) {
                    txtHostVolume.text = "$progress%"
                    sendHostControl("volume", level = progress / 100f)
                }
            }
            override fun onStartTrackingTouch(seekBar: SeekBar?) { volumeDragging = true }
            override fun onStopTrackingTouch(seekBar: SeekBar?) { volumeDragging = false }
        })

        btnBatteryOptimize.setOnClickListener { requestIgnoreBatteryOptimization() }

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
        if (homeContainer.visibility == View.VISIBLE) {
            discovery.start()
        }
    }

    override fun onPause() {
        super.onPause()
        PlaybackForegroundService.setStateListener(null)
        if (homeContainer.visibility == View.VISIBLE) {
            discovery.stop()
        }
    }

    override fun onDestroy() {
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

    private fun sendHostControl(action: String, level: Float? = null, muted: Boolean? = null) {
        startService(Intent(this, PlaybackForegroundService::class.java).apply {
            this.action = PlaybackForegroundService.ACTION_CONTROL
            putExtra(PlaybackForegroundService.EXTRA_CTRL_ACTION, action)
            if (level != null) putExtra(PlaybackForegroundService.EXTRA_CTRL_LEVEL, level)
            if (muted != null) putExtra(PlaybackForegroundService.EXTRA_CTRL_MUTED, muted)
        })
    }

    private fun renderPlayerState(state: PlayerUiState) {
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
        btnHostPrev.isEnabled = remoteOn
        btnHostPlayPause.isEnabled = remoteOn
        btnHostNext.isEnabled = remoteOn
        btnHostPlayPause.text = if (state.hostPlaying) "暂停" else "播放"

        val volOn = remoteOn && state.volumeAvailable
        btnHostMute.isEnabled = volOn
        seekHostVolume.isEnabled = volOn
        btnHostMute.text = if (state.volumeMuted) "取消静音" else "静音"
        if (volOn && !volumeDragging) {
            val pct = (state.volumeLevel * 100f).roundToInt().coerceIn(0, 100)
            seekHostVolume.progress = pct
            txtHostVolume.text = if (state.volumeMuted) "静音" else "$pct%"
        } else if (!volOn) {
            txtHostVolume.text = "—"
        }

        txtRemoteFeedback.text = state.remoteFeedback ?: when {
            !state.connected -> "连接后可远程控制主机"
            !state.remoteEnabled -> "主机未开启远程控制"
            else -> "可远程控制播放、切歌与音量"
        }
    }

    private fun refreshLanDiscovery() {
        discoveredHosts = emptyList()
        discoveredList.removeAllViews()
        discoveredHint.text = "正在扫描局域网广播…"
        discovery.stop()
        discovery.start()
    }

    private fun renderDiscoveredHosts() {
        discoveredList.removeAllViews()
        if (discoveredHosts.isEmpty()) {
            discoveredHint.text = "暂未发现主机，请确认电脑已开始广播且在同一 Wi-Fi"
            return
        }
        discoveredHint.text = "发现 ${discoveredHosts.size} 个局域网广播，点击直接加入"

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
                text = "${h.hostAddress}:${h.port}"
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

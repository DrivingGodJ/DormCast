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
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import kotlin.math.roundToInt

class MainActivity : AppCompatActivity() {

    private lateinit var homeContainer: View
    private lateinit var playerContainer: View
    private lateinit var inputJoinUrl: EditText
    private lateinit var savedRoomsList: LinearLayout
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
    private val probePool = Executors.newCachedThreadPool()
    private val roomOnlineMap = mutableMapOf<String, Boolean>()
    private var discoveredHosts: List<DiscoveredHost> = emptyList()
    private var currentRoom: SavedRoom? = null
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
        savedRoomsList = findViewById(R.id.savedRoomsList)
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
        findViewById<Button>(R.id.btnRefreshLan).setOnClickListener { refreshAllSources() }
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

        renderSavedRooms()
        refreshAllSources()
    }

    override fun onResume() {
        super.onResume()
        updateBatteryButtonState()
        PlaybackForegroundService.setStateListener { state -> renderPlayerState(state) }
        if (homeContainer.visibility == View.VISIBLE) {
            discovery.start()
            probeSavedRooms()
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
        probePool.shutdownNow()
        super.onDestroy()
    }

    private fun launchQrScanner() {
        val options = ScanOptions().apply {
            setDesiredBarcodeFormats(ScanOptions.QR_CODE)
            setPrompt("请扫描电脑端「宿舍之音」二维码（需连接同一 Wi-Fi）")
            setBeepEnabled(false)
            setOrientationLocked(true)
        }
        scanLauncher.launch(options)
    }

    private fun handleJoinUrlInput(raw: String) {
        val room = RoomStore.parseJoinUrl(raw)
        if (room == null) {
            Toast.makeText(this, "无效的加入链接，请扫描宿舍之音主机上的完整二维码（含 #join=...）", Toast.LENGTH_LONG).show()
            return
        }
        RoomStore.upsert(this, room)
        inputJoinUrl.setText("")
        openRoom(room)
    }

    private fun openRoom(room: SavedRoom) {
        currentRoom = room
        RoomStore.upsert(this, room.copy(lastUsedAt = System.currentTimeMillis()))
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
        currentRoom = null
        startService(Intent(this, PlaybackForegroundService::class.java).setAction(PlaybackForegroundService.ACTION_DISCONNECT))
        playerContainer.visibility = View.GONE
        homeContainer.visibility = View.VISIBLE
        renderSavedRooms()
        refreshAllSources()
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
        btnLocalToggle.text = if (state.paused) "继续收听" else "暂停本机收听"
        txtHwOffset.text = "额外硬件校准（蓝牙等）：${state.hardwareOffsetMs} ms"

        val targetStr = if (state.syncEnabled) "${state.targetMs.roundToInt()}ms" else "关"
        val rttStr = state.clockRttMs?.let { String.format("%.1fms", it) } ?: "—"
        val bufStr = if (state.outputLatencyMs > 0) String.format("%.0fms", state.outputLatencyMs) else "—"
        val errStr = state.alignmentErrorMs?.let { String.format("%+.1fms", it) } ?: "—"
        txtMetricsLine.text = "目标：$targetStr · 校时RTT：$rttStr · 输出缓冲：$bufStr · 偏差：$errStr"

        if (state.coverBitmap != null) imgCover.setImageBitmap(state.coverBitmap)
        else imgCover.setImageResource(R.mipmap.ic_launcher)

        val remoteOn = state.connected && state.remoteEnabled
        btnHostPrev.isEnabled = remoteOn
        btnHostPlayPause.isEnabled = remoteOn
        btnHostNext.isEnabled = remoteOn
        btnHostPlayPause.text = if (state.hostPlaying) "暂停主机" else "播放主机"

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
            !state.connected -> "连接后可远程控制主机播放、切歌与音量"
            !state.remoteEnabled -> "主机已在设置中关闭远程控制"
            else -> "可控制主机播放、暂停、切歌与音量"
        }
    }

    private fun refreshAllSources() {
        discovery.stop()
        discovery.start()
        probeSavedRooms()
    }

    private fun probeSavedRooms() {
        val rooms = RoomStore.load(this)
        if (rooms.isEmpty()) {
            renderSavedRooms()
            return
        }
        for (room in rooms) {
            probePool.execute {
                val online = runCatching {
                    val conn = (URL("http://${room.host}:${room.port}/favicon.png").openConnection() as HttpURLConnection).apply {
                        connectTimeout = 1500
                        readTimeout = 1500
                        requestMethod = "GET"
                    }
                    try {
                        conn.responseCode in 200..299
                    } finally {
                        conn.disconnect()
                    }
                }.getOrDefault(false)
                roomOnlineMap[room.id] = online
                runOnUiThread { renderSavedRooms() }
            }
        }
    }

    private fun renderSavedRooms() {
        savedRoomsList.removeAllViews()
        val rooms = RoomStore.load(this)
        if (rooms.isEmpty()) {
            val empty = TextView(this).apply {
                text = "暂无已配对的播放源。点击上方「扫码配对加入广播」连接电脑主机。"
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_muted))
                textSize = 13f
                setPadding(0, 8, 0, 8)
            }
            savedRoomsList.addView(empty)
            return
        }
        for (room in rooms) {
            val online = roomOnlineMap[room.id]
            val card = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(ContextCompat.getColor(this@MainActivity, R.color.dc_surface))
                setPadding(36, 28, 24, 28)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { bottomMargin = 20 }
                setOnClickListener { openRoom(room) }
                setOnLongClickListener {
                    AlertDialog.Builder(this@MainActivity)
                        .setTitle("移除已保存播放源")
                        .setMessage("确定移除 ${room.name} (${room.host}:${room.port}) 吗？")
                        .setPositiveButton("移除") { _, _ ->
                            RoomStore.remove(this@MainActivity, room.id)
                            renderSavedRooms()
                        }
                        .setNegativeButton("取消", null)
                        .show()
                    true
                }
            }
            val infoCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            infoCol.addView(TextView(this).apply {
                text = room.name
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_text))
                textSize = 15f
            })
            infoCol.addView(TextView(this).apply {
                text = "${room.host}:${room.port} · 长按可移除"
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_muted))
                textSize = 12f
            })
            val statusBadge = TextView(this).apply {
                text = when (online) {
                    true -> "● 在线 · 进入"
                    false -> "离线"
                    null -> "探测中…"
                }
                setTextColor(
                    ContextCompat.getColor(
                        this@MainActivity,
                        if (online == true) R.color.dc_accent else R.color.dc_muted
                    )
                )
                textSize = 13f
            }
            card.addView(infoCol)
            card.addView(statusBadge)
            savedRoomsList.addView(card)
        }
    }

    private fun renderDiscoveredHosts() {
        discoveredList.removeAllViews()
        if (discoveredHosts.isEmpty()) {
            discoveredHint.text = "暂未发现局域网内新的宿舍之音主机（请确认电脑已点击「开始广播」且连接同一 Wi-Fi）。"
            return
        }
        discoveredHint.text = "在当前 Wi-Fi 下发现 ${discoveredHosts.size} 台宿舍之音主机："

        for (h in discoveredHosts) {
            val savedRoom = RoomStore.load(this).firstOrNull {
                it.host.equals(h.hostAddress, ignoreCase = true) && it.port == h.port
            }
            val card = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(ContextCompat.getColor(this@MainActivity, R.color.dc_raised))
                setPadding(36, 26, 24, 26)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply { bottomMargin = 16 }
                setOnClickListener {
                    if (savedRoom != null) openRoom(savedRoom)
                    else launchQrScanner()
                }
            }
            val infoCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            infoCol.addView(TextView(this).apply {
                text = savedRoom?.name ?: h.serviceName
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_text))
                textSize = 14f
            })
            infoCol.addView(TextView(this).apply {
                text = "${h.hostAddress}:${h.port}"
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_muted))
                textSize = 12f
            })
            card.addView(infoCol)
            card.addView(TextView(this).apply {
                text = if (savedRoom != null) "已配对 · 进入" else "扫码配对 ↗"
                setTextColor(ContextCompat.getColor(this@MainActivity, R.color.dc_accent))
                textSize = 13f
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
            "✓ 已加入系统电池优化白名单（后台保活已开启）"
        } else {
            "开启后台保活白名单（澎湃OS / MIUI 推荐）"
        }
    }

    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimization() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (pm.isIgnoringBatteryOptimizations(packageName)) {
            Toast.makeText(this, "已处于电池优化白名单中", Toast.LENGTH_SHORT).show()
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

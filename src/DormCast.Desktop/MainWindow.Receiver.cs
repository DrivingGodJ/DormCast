using System.Diagnostics;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Networking;
using DormCast.Receiving;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Media;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    NativeTimelineReceiver? _receiver;
    LanHostDiscovery? _lanDiscovery;
    ReceiverMediaSession? _mediaSession;
    readonly List<Button> _rxJoinButtons = new();
    string _activePage = "broadcast";
    bool _rxUpdatingControls, _rxVolumeDragging, _rxProgressDragging;
    long _rxLastVolumeInput, _rxLastSeekInput;
    double _rxPendingSeekSeconds;
    string? _rxCoverRevision;

    static double EstimateLivePosition(NowPlayingInfo np)
    {
        if (!np.PositionAvailable || !double.IsFinite(np.DurationSeconds) || np.DurationSeconds <= 0)
            return 0;
        var pos = double.IsFinite(np.PositionSeconds) ? np.PositionSeconds : 0;
        if (np.Playing && np.PositionUpdatedAtUnixMs > 0)
        {
            var elapsedSec = (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - np.PositionUpdatedAtUnixMs) / 1000.0;
            if (elapsedSec > 0 && elapsedSec < 43200)
                pos += elapsedSec;
        }
        return Math.Clamp(pos, 0, np.DurationSeconds);
    }

    static string FormatTime(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0) return "--:--";
        var total = (int)Math.Floor(seconds);
        var hours = total / 3600;
        var minutes = (total % 3600) / 60;
        var secs = total % 60;
        return hours > 0 ? $"{hours}:{minutes:00}:{secs:00}" : $"{minutes:00}:{secs:00}";
    }

    void InitializeReceiverUi()
    {
        _mediaSession = new ReceiverMediaSession(DispatcherQueue, OnSmtcButtonPressed, OnSmtcSeekRequested);

        _rxRefreshLanBtn.Click += (_, _) =>
        {
            if (_host.Running || _busy) return;
            _rxLanHint.Text = "正在扫描…";
            _lanDiscovery?.Refresh();
        };
        _rxConnectBtn.Click += async (_, _) => await ConnectFromUrlInputAsync();
        _rxHardwareOffset.ValueChanged += (_, args) =>
        {
            if (_rxUpdatingControls || double.IsNaN(args.NewValue)) return;
            _receiver?.SetHardwareCorrectionMs((int)Math.Clamp(args.NewValue, 0, 1000));
        };
        _rxPlayPauseBtn.Click += (_, _) =>
        {
            if (_receiver == null) return;
            var snap = _receiver.Snapshot();
            _receiver.SetPaused(!snap.Paused);
            _ = TickReceiverAsync();
        };
        _rxDisconnectBtn.Click += async (_, _) => await DisconnectReceiverAsync();
        _rxPrevBtn.Click += async (_, _) => { if (_receiver != null) await _receiver.SendControlAsync("previous"); };
        _rxHostPlayBtn.Click += async (_, _) =>
        {
            if (_receiver == null) return;
            var snap = _receiver.Snapshot();
            var np = snap.NowPlaying;
            string action;
            if (!np.HasSession) action = "toggle";
            else if (np.Playing) action = np.CanPause ? "pause" : "toggle";
            else action = np.CanPlay ? "play" : "toggle";
            await _receiver.SendControlAsync(action);
        };
        _rxNextBtn.Click += async (_, _) => { if (_receiver != null) await _receiver.SendControlAsync("next"); };
        _rxMuteBtn.Click += async (_, _) =>
        {
            if (_receiver == null) return;
            var snap = _receiver.Snapshot();
            await _receiver.SendControlAsync("mute", muted: !snap.HostControl.Volume.Muted);
        };

        _rxVolumeSlider.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => { _rxVolumeDragging = true; }), true);
        _rxVolumeSlider.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => { _rxVolumeDragging = false; }), true);
        _rxVolumeSlider.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, _) => { _rxVolumeDragging = false; }), true);
        _rxVolumeSlider.ValueChanged += (_, args) =>
        {
            if (_rxUpdatingControls || _receiver == null || !_rxVolumeSlider.IsEnabled) return;
            _rxLastVolumeInput = Stopwatch.GetTimestamp();
            var pct = Math.Clamp(args.NewValue, 0, 100);
            _rxVolumeText.Text = $"{pct:0}%";
            _ = _receiver.SendControlAsync("volume", level: (float)(pct / 100.0));
        };

        _rxProgressSlider.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) =>
        {
            if (_rxProgressSlider.IsEnabled) _rxProgressDragging = true;
        }), true);
        PointerEventHandler finishProgressDrag = (_, _) =>
        {
            if (!_rxProgressDragging) return;
            _rxProgressDragging = false;
            if (_receiver == null || !_rxProgressSlider.IsEnabled) return;
            CommitReceiverSeek(_rxProgressSlider.Value);
        };
        _rxProgressSlider.AddHandler(UIElement.PointerReleasedEvent, finishProgressDrag, true);
        _rxProgressSlider.AddHandler(UIElement.PointerCaptureLostEvent, finishProgressDrag, true);
        _rxProgressSlider.ValueChanged += (_, args) =>
        {
            if (_rxUpdatingControls || _receiver == null || !_rxProgressSlider.IsEnabled) return;
            var target = Math.Clamp(args.NewValue, 0, Math.Max(0, _rxProgressSlider.Maximum));
            SetText(_rxPositionText, FormatTime(target));
            if (!_rxProgressDragging && Math.Abs(args.NewValue - args.OldValue) >= 0.01)
                CommitReceiverSeek(target);
        };
    }

    void CommitReceiverSeek(double targetSeconds)
    {
        var rx = _receiver;
        if (rx == null || !double.IsFinite(targetSeconds) || targetSeconds < 0) return;
        var snap = rx.Snapshot();
        var np = snap.NowPlaying;
        var remoteActive = snap.Connected && snap.HostControl.Enabled;
        if (!remoteActive || !np.PositionAvailable || !np.CanSeek || np.DurationSeconds <= 0) return;
        var clamped = Math.Clamp(targetSeconds, 0, np.DurationSeconds);
        if (_rxLastSeekInput != 0
            && Stopwatch.GetElapsedTime(_rxLastSeekInput).TotalMilliseconds < 250
            && Math.Abs(clamped - _rxPendingSeekSeconds) < 0.05)
            return;
        _rxPendingSeekSeconds = clamped;
        _rxLastSeekInput = Stopwatch.GetTimestamp();
        SetText(_rxPositionText, FormatTime(clamped));
        _ = rx.SendControlAsync("seek", position: clamped);
    }

    async void OnSmtcButtonPressed(SystemMediaTransportControlsButton button)
    {
        var rx = _receiver;
        if (rx == null || _exiting) return;
        try
        {
            var snap = rx.Snapshot();
            var np = snap.NowPlaying;
            var remoteActive = snap.Connected && snap.HostControl.Enabled;
            switch (button)
            {
                case SystemMediaTransportControlsButton.Play:
                    if (snap.Paused)
                    {
                        rx.SetPaused(false);
                        if (remoteActive && np.HasSession && !np.Playing && (np.CanPlay || np.CanPause))
                            await rx.SendControlAsync(np.CanPlay ? "play" : "toggle");
                    }
                    else if (remoteActive)
                    {
                        if (!np.HasSession)
                            await rx.SendControlAsync("toggle");
                        else if (!np.Playing && (np.CanPlay || np.CanPause))
                            await rx.SendControlAsync(np.CanPlay ? "play" : "toggle");
                    }
                    await TickReceiverAsync();
                    break;
                case SystemMediaTransportControlsButton.Pause:
                    if (remoteActive)
                    {
                        if (!np.HasSession)
                            await rx.SendControlAsync("toggle");
                        else if (np.Playing && (np.CanPause || np.CanPlay))
                            await rx.SendControlAsync(np.CanPause ? "pause" : "toggle");
                        else
                            rx.SetPaused(true);
                    }
                    else
                    {
                        rx.SetPaused(true);
                    }
                    await TickReceiverAsync();
                    break;
                case SystemMediaTransportControlsButton.Next:
                    if (remoteActive && (!np.HasSession || np.CanNext))
                        await rx.SendControlAsync("next");
                    break;
                case SystemMediaTransportControlsButton.Previous:
                    if (remoteActive && (!np.HasSession || np.CanPrevious))
                        await rx.SendControlAsync("previous");
                    break;
            }
        }
        catch (Exception ex) { AppLog.Write("SMTC button action failed", ex); }
    }

    async void OnSmtcSeekRequested(double targetSeconds)
    {
        var rx = _receiver;
        if (rx == null || _exiting || !double.IsFinite(targetSeconds) || targetSeconds < 0) return;
        try
        {
            var snap = rx.Snapshot();
            var np = snap.NowPlaying;
            var remoteActive = snap.Connected && snap.HostControl.Enabled;
            if (!remoteActive || !np.PositionAvailable || !np.CanSeek || np.DurationSeconds <= 0) return;
            var clamped = Math.Clamp(targetSeconds, 0, np.DurationSeconds);
            _rxPendingSeekSeconds = clamped;
            _rxLastSeekInput = Stopwatch.GetTimestamp();
            _rxUpdatingControls = true;
            try
            {
                if (_rxProgressSlider.Maximum != np.DurationSeconds)
                    _rxProgressSlider.Maximum = np.DurationSeconds;
                _rxProgressSlider.Value = clamped;
            }
            finally { _rxUpdatingControls = false; }
            SetText(_rxPositionText, FormatTime(clamped));
            await rx.SendControlAsync("seek", position: clamped);
            await TickReceiverAsync();
        }
        catch (Exception ex) { AppLog.Write("SMTC seek action failed", ex); }
    }

    void SelectNavPage(string tag)
    {
        _nav.SelectedItem = tag switch
        {
            "receive" => _navReceive,
            "about" => _navAbout,
            _ => _navBroadcast
        };
        SwitchNavPage(tag);
    }

    void SwitchNavPage(string tag)
    {
        if (_activePage == tag) return;
        _activePage = tag;
        _broadcastScroll.Visibility = tag == "broadcast" ? Visibility.Visible : Visibility.Collapsed;
        _receiveScroll.Visibility = tag == "receive" ? Visibility.Visible : Visibility.Collapsed;
        _aboutScroll.Visibility = tag == "about" ? Visibility.Visible : Visibility.Collapsed;

        if (tag == "receive")
        {
            if (_lanDiscovery == null)
            {
                _lanDiscovery = new LanHostDiscovery();
                _lanDiscovery.Changed += hosts => DispatcherQueue.TryEnqueue(() => RenderDiscoveredHosts(hosts));
                _lanDiscovery.Start();
            }
            else
            {
                _lanDiscovery.Refresh();
            }
            RenderDiscoveredHosts(_lanDiscovery.Hosts);
        }

        UpdateModeLockState();
    }

    async Task ConnectFromUrlInputAsync()
    {
        if (_host.Running || _busy) return;
        var room = ReceiverRoomStore.ParseJoinUrl(_rxUrlInput.Text);
        if (room == null)
        {
            _rxSyncDetail.Text = "地址或链接格式无效";
            return;
        }
        await ConnectReceiverRoomAsync(room);
    }

    async Task ConnectReceiverRoomAsync(SavedReceiverRoom room)
    {
        if (_host.Running || _busy) return;
        if (System.Net.IPAddress.TryParse(room.Host, out var ip) && TailnetInterface.IsTailnet(ip) && string.IsNullOrEmpty(room.Token))
        {
            _rxSyncDetail.Text = "请粘贴主机的完整 Tailnet 链接，包含 #join= 后的密钥";
            return;
        }
        _rxUrlInput.Text = "";
        await DisconnectReceiverAsync();
        if (_host.Running || _busy) return;

        var chosenOutput = await Task.Run(() => AudioDevices.ResolvePhysicalOutput(null)?.Id);
        if (_host.Running || _busy) return;

        var hwOffset = double.IsNaN(_rxHardwareOffset.Value) ? 0 : (int)Math.Clamp(_rxHardwareOffset.Value, 0, 1000);
        var rx = new NativeTimelineReceiver(room, chosenOutput, hwOffset);
        _receiver = rx;
        _rxCoverRevision = null;
        _rxCover.Source = null;
        _rxCoverFallback.Visibility = Visibility.Visible;
        UpdateModeLockState();
        rx.Start();
        await TickReceiverAsync();
    }

    async Task DisconnectReceiverAsync()
    {
        var old = _receiver;
        _receiver = null;
        _rxCoverRevision = null;
        _mediaSession?.Clear();
        if (old != null) await old.DisposeAsync();
        ResetReceiverPlaybackUi();
        UpdateModeLockState();
    }

    void ResetReceiverPlaybackUi()
    {
        SetText(_rxState, "未连接");
        SetText(_rxSong, "未收听");
        SetText(_rxArtist, "");
        SetText(_rxAlbum, "");
        SetText(_rxSyncDetail, "未连接");
        SetText(_rxTargetText, "—");
        SetText(_rxRttText, "—");
        SetText(_rxBufferText, "—");
        SetText(_rxErrorText, "—");
        _rxCover.Source = null;
        _rxCoverFallback.Visibility = Visibility.Visible;
        _rxPlayPauseBtn.Content = "暂停";
        _rxHostPlayBtn.Content = "播放 / 暂停";
        _rxMuteBtn.Content = "静音";
        _rxProgressDragging = false;
        _rxVolumeDragging = false;
        _rxLastSeekInput = 0;
        _rxLastVolumeInput = 0;
        _rxUpdatingControls = true;
        try
        {
            _rxProgressSlider.Maximum = 100;
            _rxProgressSlider.Value = 0;
        }
        finally { _rxUpdatingControls = false; }
        _rxProgressSlider.IsEnabled = false;
        SetText(_rxPositionText, "--:--");
        SetText(_rxDurationText, "--:--");
        SetText(_rxVolumeText, "—");
        SetText(_rxRemoteFeedback, "");
    }

    void RenderDiscoveredHosts(IReadOnlyList<DiscoveredLanHost> hosts)
    {
        _rxDiscoveredList.Children.Clear();
        _rxJoinButtons.Clear();
        if (hosts.Count == 0)
        {
            _rxLanHint.Text = "未发现局域网广播";
            UpdateModeLockState();
            return;
        }
        _rxLanHint.Text = $"发现 {hosts.Count} 台广播主机";
        foreach (var host in hosts)
        {
            var title = Label(host.FriendlyName, 14);
            title.FontWeight = FontWeights.SemiBold;
            var subtitle = Label($"{host.IpAddress}:{host.Port}", 12);
            var info = new StackPanel { Spacing = 2 };
            info.Children.Add(title);
            info.Children.Add(subtitle);

            var joinBtn = ActionButton("加入");
            joinBtn.Click += async (_, _) => await ConnectReceiverRoomAsync(
                SavedReceiverRoom.Direct(host.FriendlyName, host.IpAddress.ToString(), host.Port));
            _rxJoinButtons.Add(joinBtn);

            _rxDiscoveredList.Children.Add(RowSplit(info, joinBtn, 10));
        }
        RefreshThemeColors();
        UpdateModeLockState();
    }

    async Task TickReceiverAsync()
    {
        var rx = _receiver;
        if (rx == null || _exiting) return;
        var snap = rx.Snapshot();
        var displayTitle = string.IsNullOrWhiteSpace(snap.NowPlaying.Title) ? snap.RoomName : snap.NowPlaying.Title;
        SetText(_rxState, snap.State);
        SetText(_rxSong, displayTitle);
        SetText(_rxArtist, snap.NowPlaying.Artist);
        SetText(_rxAlbum, snap.NowPlaying.Album);
        SetText(_rxSyncDetail, snap.Detail);
        SetText(_rxTargetText, snap.SyncEnabled ? $"{snap.TargetMs:0} ms" : "—");
        SetText(_rxRttText, snap.ClockRttMs is { } rtt ? $"{rtt:0.0} ms" : "—");
        SetText(_rxBufferText, snap.OutputLatencyMs > 0 ? $"{snap.OutputLatencyMs:0.0} ms" : "—");
        SetText(_rxErrorText, snap.AlignmentErrorMs is { } err ? $"{err:+0.0;-0.0;0.0} ms" : "—");
        _rxPlayPauseBtn.Content = snap.Paused ? "继续" : "暂停";

        var np = snap.NowPlaying;
        var remoteActive = snap.Connected && snap.HostControl.Enabled;

        // Play / Pause (2 modes: stateful when HasSession, toggle-only when !HasSession)
        _rxHostPlayBtn.Content = np.HasSession
            ? (np.Playing ? "暂停主机" : "播放主机")
            : "播放 / 暂停";
        _rxHostPlayBtn.IsEnabled = remoteActive && (!np.HasSession || np.CanPlay || np.CanPause);

        // Previous / Next follow session capabilities when HasSession
        _rxPrevBtn.IsEnabled = remoteActive && (!np.HasSession || np.CanPrevious);
        _rxNextBtn.IsEnabled = remoteActive && (!np.HasSession || np.CanNext);

        // Volume is ALWAYS operable whenever remoteActive is true
        _rxMuteBtn.IsEnabled = remoteActive;
        _rxVolumeSlider.IsEnabled = remoteActive;
        _rxMuteBtn.Content = snap.HostControl.Volume.Muted ? "取消静音" : "静音";

        // Progress bar: interactive ONLY when remoteActive && PositionAvailable && CanSeek && DurationSeconds > 0
        var hasTimeline = snap.Connected && np.PositionAvailable && double.IsFinite(np.DurationSeconds) && np.DurationSeconds > 0;
        var canSeekProgress = remoteActive && hasTimeline && np.CanSeek;
        _rxProgressSlider.IsEnabled = canSeekProgress;
        if (!canSeekProgress) _rxProgressDragging = false;

        var livePosition = hasTimeline ? EstimateLivePosition(np) : 0;
        var recentSeek = _rxLastSeekInput != 0 && Stopwatch.GetElapsedTime(_rxLastSeekInput).TotalMilliseconds <= 600;
        var displayedPosition = hasTimeline
            ? (_rxProgressDragging
                ? Math.Clamp(_rxProgressSlider.Value, 0, np.DurationSeconds)
                : recentSeek
                    ? Math.Clamp(_rxPendingSeekSeconds, 0, np.DurationSeconds)
                    : livePosition)
            : 0;

        if (hasTimeline)
        {
            if (!_rxProgressDragging && !recentSeek)
            {
                _rxUpdatingControls = true;
                try
                {
                    if (Math.Abs(_rxProgressSlider.Maximum - np.DurationSeconds) >= 0.01)
                        _rxProgressSlider.Maximum = np.DurationSeconds;
                    _rxProgressSlider.Value = livePosition;
                }
                finally { _rxUpdatingControls = false; }
                SetText(_rxPositionText, FormatTime(livePosition));
            }
            SetText(_rxDurationText, FormatTime(np.DurationSeconds));
        }
        else
        {
            _rxUpdatingControls = true;
            try
            {
                _rxProgressSlider.Maximum = 100;
                _rxProgressSlider.Value = 0;
            }
            finally { _rxUpdatingControls = false; }
            SetText(_rxPositionText, "--:--");
            SetText(_rxDurationText, "--:--");
        }

        var smtcPlaying = snap.Connected && !snap.Paused && (!np.HasSession || np.Playing);
        _mediaSession?.Update(
            displayTitle,
            np.Artist,
            np.Album,
            smtcPlaying,
            remoteActive,
            hasSession: np.HasSession,
            canPrevious: np.CanPrevious,
            canNext: np.CanNext,
            positionAvailable: hasTimeline,
            positionSeconds: displayedPosition,
            durationSeconds: hasTimeline ? np.DurationSeconds : 0);

        if (remoteActive)
        {
            var recentVol = _rxLastVolumeInput != 0 && Stopwatch.GetElapsedTime(_rxLastVolumeInput).TotalMilliseconds <= 600;
            if (!_rxVolumeDragging && !recentVol)
            {
                if (snap.HostControl.Volume.Available)
                {
                    _rxUpdatingControls = true;
                    try { _rxVolumeSlider.Value = Math.Round(snap.HostControl.Volume.Level * 100); }
                    finally { _rxUpdatingControls = false; }
                }
                SetText(_rxVolumeText, snap.HostControl.Volume.Muted ? "静音" : $"{_rxVolumeSlider.Value:0}%");
            }
        }
        else SetText(_rxVolumeText, "—");

        SetText(_rxRemoteFeedback, snap.LastControlFeedback ?? (remoteActive ? "" : snap.Connected ? "主机未开启远程控制" : ""));

        if (_rxCoverRevision != snap.NowPlaying.CoverRevision)
        {
            _rxCoverRevision = snap.NowPlaying.CoverRevision;
            if (string.IsNullOrWhiteSpace(_rxCoverRevision))
            {
                _rxCover.Source = null;
                _rxCoverFallback.Visibility = Visibility.Visible;
                if (_mediaSession != null) await _mediaSession.UpdateThumbnailAsync(null, null);
            }
            else
            {
                var revision = _rxCoverRevision;
                var bytes = await rx.FetchCoverAsync(revision, _exitCancel.Token);
                if (_receiver == rx && _rxCoverRevision == revision)
                {
                    if (_mediaSession != null) await _mediaSession.UpdateThumbnailAsync(revision, bytes);
                    if (bytes != null)
                    {
                        try
                        {
                            _rxCover.Source = await DecodeAsync(bytes, 320);
                            _rxCoverFallback.Visibility = Visibility.Collapsed;
                        }
                        catch { _rxCover.Source = null; _rxCoverFallback.Visibility = Visibility.Visible; }
                    }
                    else
                    {
                        _rxCover.Source = null;
                        _rxCoverFallback.Visibility = Visibility.Visible;
                    }
                }
            }
        }
    }

    async Task DisposeReceiverAsync()
    {
        _lanDiscovery?.Dispose();
        _lanDiscovery = null;
        _mediaSession?.Dispose();
        _mediaSession = null;
        var rx = _receiver;
        _receiver = null;
        if (rx != null) await rx.DisposeAsync();
    }
}

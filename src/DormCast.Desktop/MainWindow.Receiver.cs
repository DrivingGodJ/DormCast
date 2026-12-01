using System.Diagnostics;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Networking;
using DormCast.Receiving;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Media;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    NativeTimelineReceiver? _receiver;
    LanHostDiscovery? _lanDiscovery;
    ReceiverMediaSession? _mediaSession;
    readonly List<Button> _rxJoinButtons = new();
    string _activePage = "broadcast";
    bool _rxUpdatingControls, _rxVolumeDragging;
    long _rxLastVolumeInput;
    string? _rxCoverRevision;

    void InitializeReceiverUi()
    {
        _mediaSession = new ReceiverMediaSession(DispatcherQueue, OnSmtcButtonPressed);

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
            var action = snap.NowPlaying.Playing ? "pause" : snap.NowPlaying.HasSession ? "play" : "toggle";
            await _receiver.SendControlAsync(action);
        };
        _rxNextBtn.Click += async (_, _) => { if (_receiver != null) await _receiver.SendControlAsync("next"); };
        _rxMuteBtn.Click += async (_, _) =>
        {
            if (_receiver == null) return;
            var snap = _receiver.Snapshot();
            await _receiver.SendControlAsync("mute", muted: !snap.HostControl.Volume.Muted);
        };
        _rxVolumeSlider.PointerPressed += (_, _) => { _rxVolumeDragging = true; };
        _rxVolumeSlider.PointerReleased += (_, _) => { _rxVolumeDragging = false; };
        _rxVolumeSlider.ValueChanged += (_, args) =>
        {
            if (_rxUpdatingControls || _receiver == null || !_rxVolumeSlider.IsEnabled) return;
            _rxLastVolumeInput = Stopwatch.GetTimestamp();
            var pct = Math.Clamp(args.NewValue, 0, 100);
            _rxVolumeText.Text = $"{pct:0}%";
            _ = _receiver.SendControlAsync("volume", level: (float)(pct / 100.0));
        };
    }

    async void OnSmtcButtonPressed(SystemMediaTransportControlsButton button)
    {
        var rx = _receiver;
        if (rx == null || _exiting) return;
        try
        {
            var snap = rx.Snapshot();
            var remoteActive = snap.Connected && snap.HostControl.Enabled;
            switch (button)
            {
                case SystemMediaTransportControlsButton.Play:
                    if (snap.Paused) rx.SetPaused(false);
                    if (remoteActive && !snap.NowPlaying.Playing)
                        await rx.SendControlAsync("play");
                    await TickReceiverAsync();
                    break;
                case SystemMediaTransportControlsButton.Pause:
                    if (remoteActive && snap.NowPlaying.Playing)
                        await rx.SendControlAsync("pause");
                    else
                        rx.SetPaused(true);
                    await TickReceiverAsync();
                    break;
                case SystemMediaTransportControlsButton.Next:
                    if (remoteActive) await rx.SendControlAsync("next");
                    break;
                case SystemMediaTransportControlsButton.Previous:
                    if (remoteActive) await rx.SendControlAsync("previous");
                    break;
            }
        }
        catch (Exception ex) { AppLog.Write("SMTC button action failed", ex); }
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
        _rxUrlInput.Text = "";
        await ConnectReceiverRoomAsync(room);
    }

    async Task ConnectReceiverRoomAsync(SavedReceiverRoom room)
    {
        if (_host.Running || _busy) return;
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

        var remoteActive = snap.Connected && snap.HostControl.Enabled;
        _rxPrevBtn.IsEnabled = _rxHostPlayBtn.IsEnabled = _rxNextBtn.IsEnabled = remoteActive;
        _rxHostPlayBtn.Content = snap.NowPlaying.Playing ? "暂停" : "播放";
        var volActive = remoteActive && snap.HostControl.Volume.Available;
        _rxMuteBtn.IsEnabled = _rxVolumeSlider.IsEnabled = volActive;
        _rxMuteBtn.Content = snap.HostControl.Volume.Muted ? "取消静音" : "静音";

        var smtcPlaying = snap.Connected && !snap.Paused && (!snap.NowPlaying.HasSession || snap.NowPlaying.Playing);
        _mediaSession?.Update(displayTitle, snap.NowPlaying.Artist, snap.NowPlaying.Album, smtcPlaying, remoteActive);

        if (volActive)
        {
            if (!_rxVolumeDragging && Stopwatch.GetElapsedTime(_rxLastVolumeInput).TotalMilliseconds > 600)
            {
                _rxUpdatingControls = true;
                try { _rxVolumeSlider.Value = Math.Round(snap.HostControl.Volume.Level * 100); }
                finally { _rxUpdatingControls = false; }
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

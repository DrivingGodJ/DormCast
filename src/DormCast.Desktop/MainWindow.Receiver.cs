using System.Diagnostics;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Networking;
using DormCast.Receiving;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    NativeTimelineReceiver? _receiver;
    LanHostDiscovery? _lanDiscovery;
    bool _receiveMode, _rxUpdatingControls, _rxVolumeDragging;
    long _rxLastVolumeInput;
    string? _rxCoverRevision;

    void InitializeReceiverUi()
    {
        _tabBroadcast.Click += (_, _) => SwitchRootPage(false);
        _tabReceive.Click += (_, _) => SwitchRootPage(true);
        _rxRefreshLanBtn.Click += (_, _) =>
        {
            _rxLanHint.Text = "正在重新扫描局域网广播主机…";
            _lanDiscovery?.Refresh();
            RenderSavedRooms();
        };
        _rxConnectBtn.Click += async (_, _) => await ConnectFromUrlInputAsync();
        _rxOutputCombo.SelectionChanged += (_, _) =>
        {
            if (_rxUpdatingControls || _rxOutputCombo.SelectedItem is not AudioDeviceChoice chosen || chosen.IsVirtual) return;
            _receiver?.SetOutputDevice(chosen.Id);
        };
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

    void SwitchRootPage(bool receivePage)
    {
        if (_receiveMode == receivePage) return;
        _receiveMode = receivePage;
        _broadcastScroll.Visibility = receivePage ? Visibility.Collapsed : Visibility.Visible;
        _receiveScroll.Visibility = receivePage ? Visibility.Visible : Visibility.Collapsed;
        RefreshThemeColors();

        if (receivePage)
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
            _ = RefreshReceiverDevicesAsync();
            RenderSavedRooms();
            RenderDiscoveredHosts(_lanDiscovery.Hosts);
            _detail.Text = "接收模式：使用原生时间轴引擎直连主机 /stream，建议仅在一台未广播的电脑上接收以免回授。";
        }
        else
        {
            _detail.Text = "广播模式：请确保电脑与所有收听设备连接在同一个 Wi-Fi / 局域网中。";
        }
    }

    async Task RefreshReceiverDevicesAsync()
    {
        try
        {
            var currentId = (_rxOutputCombo.SelectedItem as AudioDeviceChoice)?.Id;
            var snapshot = await Task.Run(() =>
            {
                var renders = AudioDevices.RenderDevices();
                var physical = AudioDevices.PhysicalOutputDevices(renders);
                var chosen = AudioDevices.ResolvePhysicalOutput(currentId, renders);
                return new { physical, chosen };
            });
            _rxUpdatingControls = true;
            try
            {
                _rxOutputCombo.ItemsSource = snapshot.physical;
                _rxOutputCombo.SelectedItem = snapshot.chosen;
            }
            finally { _rxUpdatingControls = false; }
        }
        catch (Exception ex) { AppLog.Write("Refresh receiver devices", ex); }
    }

    async Task ConnectFromUrlInputAsync()
    {
        var room = ReceiverRoomStore.ParseJoinUrl(_rxUrlInput.Text);
        if (room == null)
        {
            _rxSyncDetail.Text = "加入链接格式无效，请粘贴主机完整的链接（包含 #join=64位密钥）。";
            return;
        }
        ReceiverRoomStore.Upsert(room);
        _rxUrlInput.Text = "";
        RenderSavedRooms();
        await ConnectReceiverRoomAsync(room);
    }

    async Task ConnectReceiverRoomAsync(SavedReceiverRoom room)
    {
        await DisconnectReceiverAsync();
        if (_rxOutputCombo.ItemsSource == null) await RefreshReceiverDevicesAsync();
        var chosenOutput = (_rxOutputCombo.SelectedItem as AudioDeviceChoice)?.Id;
        var hwOffset = double.IsNaN(_rxHardwareOffset.Value) ? 0 : (int)_rxHardwareOffset.Value;
        ReceiverRoomStore.Upsert(room with { LastUsedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() });
        RenderSavedRooms();

        var rx = new NativeTimelineReceiver(room, chosenOutput, hwOffset);
        _receiver = rx;
        _rxCoverRevision = null;
        _rxCover.Source = null;
        _rxCoverFallback.Visibility = Visibility.Visible;
        _rxPlayPauseBtn.IsEnabled = true;
        _rxDisconnectBtn.IsEnabled = true;
        rx.Start();
        await TickReceiverAsync();
    }

    async Task DisconnectReceiverAsync()
    {
        var old = _receiver;
        _receiver = null;
        _rxCoverRevision = null;
        if (old != null) await old.DisposeAsync();
        ResetReceiverPlaybackUi();
    }

    void ResetReceiverPlaybackUi()
    {
        SetText(_rxState, "未连接房间");
        SetText(_rxSong, "选择或扫码加入主机广播");
        SetText(_rxArtist, "连接后使用原生时间轴引擎超低抖动同步播放");
        SetText(_rxAlbum, "");
        SetText(_rxSyncDetail, "等待连接局域网主机。");
        SetText(_rxTargetText, "—");
        SetText(_rxRttText, "—");
        SetText(_rxBufferText, "—");
        SetText(_rxErrorText, "—");
        _rxCover.Source = null;
        _rxCoverFallback.Visibility = Visibility.Visible;
        _rxPlayPauseBtn.IsEnabled = false;
        _rxPlayPauseBtn.Content = "暂停本机收听";
        _rxDisconnectBtn.IsEnabled = false;
        _rxPrevBtn.IsEnabled = _rxHostPlayBtn.IsEnabled = _rxNextBtn.IsEnabled = _rxMuteBtn.IsEnabled = false;
        _rxVolumeSlider.IsEnabled = false;
        SetText(_rxVolumeText, "—");
        SetText(_rxRemoteFeedback, "连接后可远程控制主机播放、切歌与音量");
    }

    void RenderSavedRooms()
    {
        _rxSavedList.Children.Clear();
        var rooms = ReceiverRoomStore.Load();
        if (rooms.Count == 0)
        {
            _rxSavedList.Children.Add(Label("暂无已保存房间，可从主机复制链接并点击「连接并收听」。", 12));
            return;
        }
        foreach (var room in rooms)
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Cell(row, Stack(Label(room.Name, 14), Label($"{room.Host}:{room.Port}", 11)), 0);
            var joinBtn = ActionButton("收听");
            joinBtn.Click += async (_, _) => await ConnectReceiverRoomAsync(room);
            var delBtn = ActionButton("删除");
            delBtn.Click += (_, _) => { ReceiverRoomStore.Remove(room.Id); RenderSavedRooms(); };
            Cell(row, joinBtn, 1);
            Cell(row, delBtn, 2);
            _rxSavedList.Children.Add(row);
        }
    }

    void RenderDiscoveredHosts(IReadOnlyList<DiscoveredLanHost> hosts)
    {
        _rxDiscoveredList.Children.Clear();
        if (hosts.Count == 0)
        {
            _rxLanHint.Text = "暂未探测到同一局域网下的主机，可点击「刷新局域网探测」或直接粘贴加入链接。";
            return;
        }
        _rxLanHint.Text = $"已发现 {hosts.Count} 台局域网广播主机（若首次连接，可一键填入主机的地址与端口号再补全 #join=...）：";
        var saved = ReceiverRoomStore.Load();
        foreach (var host in hosts)
        {
            var matched = saved.FirstOrDefault(r =>
                r.Port == host.Port &&
                (r.Host.Equals(host.HostName, StringComparison.OrdinalIgnoreCase) || r.Host == host.IpAddress.ToString()));
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Cell(row, Stack(Label(matched?.Name ?? host.HostName, 14), Label($"{host.IpAddress}:{host.Port} · {(matched != null ? "已配对密钥" : "需补全 #join 密钥")}", 11)), 0);
            var btn = ActionButton(matched != null ? "直接收听" : "填入地址");
            btn.Click += async (_, _) =>
            {
                if (matched != null) await ConnectReceiverRoomAsync(matched);
                else
                {
                    _rxUrlInput.Text = $"http://{host.IpAddress}:{host.Port}/#join=";
                    _rxUrlInput.Focus(FocusState.Programmatic);
                    _rxUrlInput.SelectionStart = _rxUrlInput.Text.Length;
                }
            };
            Cell(row, btn, 1);
            _rxDiscoveredList.Children.Add(row);
        }
    }

    async Task TickReceiverAsync()
    {
        var rx = _receiver;
        if (rx == null || _exiting) return;
        var snap = rx.Snapshot();
        SetText(_rxState, snap.State);
        SetText(_rxSong, string.IsNullOrWhiteSpace(snap.NowPlaying.Title) ? $"{snap.RoomName} · 正在同步" : snap.NowPlaying.Title);
        SetText(_rxArtist, string.IsNullOrWhiteSpace(snap.NowPlaying.Artist) ? "等待主机媒体信息" : snap.NowPlaying.Artist);
        SetText(_rxAlbum, snap.NowPlaying.Album);
        SetText(_rxSyncDetail, snap.Detail);
        SetText(_rxTargetText, snap.SyncEnabled ? $"{snap.TargetMs:0} ms" : "未启用");
        SetText(_rxRttText, snap.ClockRttMs is { } rtt ? $"{rtt:0.0} ms" : "—");
        SetText(_rxBufferText, snap.OutputLatencyMs > 0 ? $"{snap.OutputLatencyMs:0.0} ms" : "—");
        SetText(_rxErrorText, snap.AlignmentErrorMs is { } err ? $"{err:+0.0;-0.0;0.0} ms" : "—");
        _rxPlayPauseBtn.Content = snap.Paused ? "继续收听" : "暂停本机收听";

        var remoteActive = snap.Connected && snap.HostControl.Enabled;
        _rxPrevBtn.IsEnabled = _rxHostPlayBtn.IsEnabled = _rxNextBtn.IsEnabled = remoteActive;
        _rxHostPlayBtn.Content = snap.NowPlaying.Playing ? "暂停主机" : "播放主机";
        var volActive = remoteActive && snap.HostControl.Volume.Available;
        _rxMuteBtn.IsEnabled = _rxVolumeSlider.IsEnabled = volActive;
        _rxMuteBtn.Content = snap.HostControl.Volume.Muted ? "取消静音" : "主机静音";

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

        SetText(_rxRemoteFeedback, snap.LastControlFeedback ?? (remoteActive ? "可远程控制主机播放、切歌与音量" : snap.Connected ? "主机已关闭网页/接收端遥控" : "连接后可远程控制主机播放、切歌与音量"));

        if (_rxCoverRevision != snap.NowPlaying.CoverRevision)
        {
            _rxCoverRevision = snap.NowPlaying.CoverRevision;
            if (string.IsNullOrWhiteSpace(_rxCoverRevision))
            {
                _rxCover.Source = null;
                _rxCoverFallback.Visibility = Visibility.Visible;
            }
            else
            {
                var bytes = await rx.FetchCoverAsync(_rxCoverRevision, _exitCancel.Token);
                if (bytes != null && _receiver == rx && _rxCoverRevision == snap.NowPlaying.CoverRevision)
                {
                    try
                    {
                        _rxCover.Source = await DecodeAsync(bytes, 320);
                        _rxCoverFallback.Visibility = Visibility.Collapsed;
                    }
                    catch { _rxCover.Source = null; _rxCoverFallback.Visibility = Visibility.Visible; }
                }
            }
        }
    }

    async Task DisposeReceiverAsync()
    {
        _lanDiscovery?.Dispose();
        _lanDiscovery = null;
        var rx = _receiver;
        _receiver = null;
        if (rx != null) await rx.DisposeAsync();
    }
}

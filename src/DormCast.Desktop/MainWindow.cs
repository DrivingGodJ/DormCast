using System.Diagnostics;
using System.Runtime.InteropServices;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Networking;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Storage.Streams;

namespace DormCast.Desktop;

public sealed partial class MainWindow : Window
{
    readonly BroadcastHost _host = new();
    readonly NowPlayingService _music = new();
    readonly SpeakerVolumeController _volume;
    readonly DispatcherQueueTimer _timer;
    readonly NativeTray _tray;
    BroadcastOptions _options = BroadcastOptions.Load();
    readonly CancellationTokenSource _exitCancel = new();
    readonly nint _window;
    bool _busy, _exiting, _presenting, _ticking, _dialogOpen, _updatingOutputs, _downloadingAsset;
    long _lastInput;
    string? _coverRevision;
    AudioDeviceChoice? _virtualCable;
    TailnetInterface? _tailnetInterface;
    static readonly Version CurrentVersion = NormalizeVersion(typeof(MainWindow).Assembly.GetName().Version);
    static Version NormalizeVersion(Version? v) => v == null ? BroadcastHost.AppVersion : new Version(v.Major, v.Minor, Math.Max(0, v.Build));

    public MainWindow()
    {
        Title = $"宿舍之音 · DormCast {CurrentVersion}";
        _window = WinRT.Interop.WindowNative.GetWindowHandle(this);
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "dormcast.ico"));
        var scale = GetDpiForWindow(_window) / 96.0;
        var display = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var width = Math.Min((int)(1200 * scale), display.Width - 48);
        var height = Math.Min((int)(840 * scale), display.Height - 48);
        AppWindow.Resize(new SizeInt32(width, height));
        AppWindow.Move(new PointInt32(display.X + (display.Width - width) / 2, display.Y + (display.Height - height) / 2));

        BuildLayout();
        Content = _root;
        InitializeTheme();

        _updatingOutputs = true;
        try
        {
            _name.Text = _options.Name;
            _port.Value = _options.Port;
            _hostPlayback.IsChecked = _options.HostPlayback;
            _remoteControl.IsOn = _options.RemoteControlEnabled;
            _hostHardwareCorrection.Value = _options.HostHardwareCorrectionMs;
            _tailnetEnabled.IsChecked = _options.TailnetEnabled;
        }
        finally { _updatingOutputs = false; }

        _volume = new SpeakerVolumeController(_options.OutputDeviceId);
        _music.Start();
        _tray = new NativeTray(_window, DispatcherQueue, ShowMain, StopAsync, ExitAsync);
        AppWindow.Closing += (_, e) => { if (!_exiting) { e.Cancel = true; SetDiscoveryVisible(false); AppWindow.Hide(); } };

        _nav.SelectionChanged += (_, args) =>
        {
            var tag = (args.SelectedItemContainer?.Tag as string)
                ?? ((args.SelectedItem as NavigationViewItem)?.Tag as string)
                ?? "broadcast";
            SwitchNavPage(tag);
        };
        _nav.SelectedItem = _navBroadcast;

        _start.Click += async (_, _) => { if (_host.Running) await StopAsync(); else await StartAsync(); };
        _copy.Click += (_, _) => Copy(DisplayedJoinUrl);
        _joinMode.SelectionChanged += async (_, e) =>
        {
            if (_syncingJoinMode || e.AddedItems.Count == 0) return;
            var mode = ReferenceEquals(e.AddedItems[0], _joinModeTailnet) ? JoinDisplayMode.Tailnet
                : ReferenceEquals(e.AddedItems[0], _joinModeIpv4) ? JoinDisplayMode.Ipv4
                : JoinDisplayMode.Fixed;
            await SwitchJoinModeAsync(mode);
        };
        _refresh.Click += async (_, _) => await RefreshNetworkAsync();
        _update.Click += async (_, _) => await CheckUpdateAsync();
        _aboutInstallUpdateBtn.Click += async (_, _) => { if (_pendingUpdate != null) await ShowDiscoveredUpdateAsync(_pendingUpdate); };
        _exitBtn.Click += async (_, _) => await ExitAsync();
        _driverHelp.Click += async (_, _) => await DriverGuideAsync();
        _diagnosticsBtn.Click += async (_, _) => await SaveDiagnosticsAsync();

        _captureDevice.SelectionChanged += (_, _) => OnAudioSelectionChanged();
        _output.SelectionChanged += (_, _) => OnAudioSelectionChanged();
        _hostPlayback.Click += (_, _) => OnAudioSelectionChanged();
        _tailnetEnabled.Click += (_, _) => OnTailnetToggled();
        _remoteControl.Toggled += (_, _) => OnRemoteControlToggled();
        _hostHardwareCorrection.ValueChanged += (_, args) => OnHostHardwareCorrectionChanged(args.NewValue);
        _name.LostFocus += (_, _) => OnNameChanged();
        _port.ValueChanged += (_, args) => OnPortChanged(args.NewValue);

        _downloadApk.Click += async (_, _) => await DownloadLatestAssetToDesktopAsync(isApk: true);
        _downloadExe.Click += async (_, _) => await DownloadLatestAssetToDesktopAsync(isApk: false);

        InitializeReceiverUi();

        _slider.ValueChanged += (_, _) =>
        {
            if (_presenting || !_slider.IsEnabled) return;
            _lastInput = Stopwatch.GetTimestamp();
            _percent.Text = $"{_slider.Value:0}%";
            _volume.RequestLevel((float)_slider.Value / 100);
        };

        _timer = DispatcherQueue.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(500);
        _timer.Tick += async (_, _) => await TickAsync();
        _timer.Start();

        UpdateModeLockState();
        _ = InitializeAsync();
    }

    async Task InitializeAsync()
    {
        try
        {
            await Task.Run(DefaultAudioRoute.RecoverIfNeeded);
            await RefreshNetworkAsync();
            if (_virtualCable == null && _captureDevice.SelectedItem == null) await DriverGuideAsync();
            _ = CheckUpdateOnStartupAsync();
        }
        catch (Exception ex) { _detail.Text = ex.Message; AppLog.Write("Desktop initialization", ex); }
    }

    void TryPersistOptions()
    {
        var updated = _options;
        _ = Task.Run(() =>
        {
            try { updated.Save(); }
            catch (ArgumentException) { }
            catch (Exception ex) { AppLog.Write("Save broadcast options", ex); }
        });
    }

    void OnNameChanged()
    {
        if (_updatingOutputs || _host.Running) return;
        var trimmed = _name.Text.Trim();
        if (trimmed.Length is < 1 or > 60 || trimmed == _options.Name) return;
        _options = _options with { Name = trimmed };
        TryPersistOptions();
    }

    void OnPortChanged(double value)
    {
        if (_updatingOutputs || _host.Running || double.IsNaN(value)) return;
        var port = (int)Math.Clamp(value, 1024, 65535);
        if (port == _options.Port) return;
        _options = _options with { Port = port };
        TryPersistOptions();
    }

    void OnRemoteControlToggled()
    {
        if (_updatingOutputs || _host.Running) return;
        if (_remoteControl.IsOn == _options.RemoteControlEnabled) return;
        _options = _options with { RemoteControlEnabled = _remoteControl.IsOn };
        TryPersistOptions();
    }

    void OnTailnetToggled()
    {
        if (_updatingOutputs || _host.Running) return;
        _options = _options with { TailnetEnabled = _tailnetEnabled.IsChecked == true };
        TryPersistOptions();
        UpdateTailnetStatus();
        UpdateModeLockState();
    }

    void UpdateTailnetStatus()
    {
        _tailnetStatus.Text = _tailnetInterface != null
            ? $"{_tailnetInterface.Name} · {_tailnetInterface.Address}"
            : _tailnetEnabled.IsChecked == true
                ? "请连接 Tailscale 后刷新网卡，或关闭此项"
                : "连接 Tailscale 后刷新网卡";
    }

    void OnHostHardwareCorrectionChanged(double value)
    {
        if (_updatingOutputs || _host.Running || double.IsNaN(value)) return;
        var ms = (int)Math.Clamp(value, 0, 1000);
        if (ms == _options.HostHardwareCorrectionMs) return;
        _options = _options with { HostHardwareCorrectionMs = ms };
        TryPersistOptions();
    }

    void OnAudioSelectionChanged()
    {
        if (_updatingOutputs || _host.Running) return;
        var hostSound = _hostPlayback.IsChecked == true;
        var chosenCapture = _captureDevice.SelectedItem as AudioDeviceChoice;
        var chosenOutput = _output.SelectedItem as AudioDeviceChoice;
        if (chosenOutput != null && !chosenOutput.IsVirtual)
            _volume.Configure(chosenOutput.Id);
        _options = _options with
        {
            SyncEnabled = true,
            HostPlayback = hostSound,
            CaptureDeviceId = chosenCapture?.Id ?? _options.CaptureDeviceId,
            OutputDeviceId = chosenOutput != null && !chosenOutput.IsVirtual ? chosenOutput.Id : _options.OutputDeviceId
        };
        TryPersistOptions();
        UpdateCaptureHint();
        UpdateModeLockState();
    }

    void UpdateCaptureHint()
    {
        var capture = _captureDevice.SelectedItem as AudioDeviceChoice;
        if (capture == null)
        {
            _virtualStatus.Text = "未检测到虚拟声卡";
            return;
        }
        _virtualStatus.Text = capture.IsCaptureInput
            ? $"采集输入：{capture.Name}"
            : $"虚拟声卡：{capture.Name}";
    }

    void UpdateStartAvailability()
    {
        var hasNic = _nic.SelectedItem is LanInterface;
        var hasCapture = _captureDevice.SelectedItem is AudioDeviceChoice;
        var hostSound = _hostPlayback.IsChecked == true;
        var hasOutput = _output.SelectedItem is AudioDeviceChoice d && !d.IsVirtual;
        _driverHelp.Visibility = _virtualCable != null ? Visibility.Collapsed : Visibility.Visible;

        if (_receiver != null)
        {
            _start.IsEnabled = false;
            _start.Content = "开始广播";
            return;
        }
        if (_busy)
        {
            _start.IsEnabled = false;
            _start.Content = "处理中…";
            return;
        }
        if (_host.Running)
        {
            _start.IsEnabled = true;
            _start.Content = "停止广播";
            return;
        }
        if (!hasCapture)
        {
            _start.IsEnabled = false;
            _start.Content = "请配置采集设备";
            return;
        }
        if (hostSound && !hasOutput)
        {
            _start.IsEnabled = false;
            _start.Content = "请选择输出设备";
            return;
        }
        _start.Content = "开始广播";
        _start.IsEnabled = hasNic;
    }

    void UpdateModeLockState()
    {
        var broadcastLocked = _receiver != null;
        var receiveLocked = _host.Running || _busy;
        var canEditBroadcast = !broadcastLocked && !receiveLocked;
        var hostSound = _hostPlayback.IsChecked == true;

        // Broadcast page mutual exclusion
        _broadcastLockNotice.Visibility = broadcastLocked ? Visibility.Visible : Visibility.Collapsed;
        _broadcastPageContent.Opacity = broadcastLocked ? 0.52 : 1.0;

        _name.IsEnabled = canEditBroadcast;
        _remoteControl.IsEnabled = canEditBroadcast;
        _captureDevice.IsEnabled = canEditBroadcast;
        _hostPlayback.IsEnabled = canEditBroadcast;
        _output.IsEnabled = canEditBroadcast && hostSound;
        _hostHardwareCorrection.IsEnabled = canEditBroadcast && hostSound;
        _nic.IsEnabled = canEditBroadcast;
        _port.IsEnabled = canEditBroadcast;
        _refresh.IsEnabled = canEditBroadcast;
        _tailnetEnabled.IsEnabled = canEditBroadcast && (_tailnetInterface != null || _tailnetEnabled.IsChecked == true);
        _driverHelp.IsEnabled = canEditBroadcast;
        SyncJoinModeAvailability();
        _copy.IsEnabled = !broadcastLocked && !_busy && _host.Running;
        _downloadApk.IsEnabled = !broadcastLocked && !_downloadingAsset;
        _downloadExe.IsEnabled = !broadcastLocked && !_downloadingAsset;
        _diagnosticsBtn.IsEnabled = !broadcastLocked;
        _slider.IsEnabled = !broadcastLocked && _volume.Current != null;
        UpdateStartAvailability();

        // Receive page mutual exclusion & listening gate
        _rxLockNotice.Visibility = receiveLocked ? Visibility.Visible : Visibility.Collapsed;
        _rxPageContent.Opacity = receiveLocked ? 0.52 : 1.0;

        var canDiscover = !receiveLocked;
        SetDiscoveryVisible(!_exiting && _activePage == "receive" && AppWindow.IsVisible && canDiscover);
        _rxRefreshLanBtn.IsEnabled = canDiscover;
        _rxUrlInput.IsEnabled = canDiscover;
        _rxConnectBtn.IsEnabled = canDiscover;
        foreach (var btn in _rxJoinButtons) btn.IsEnabled = canDiscover;

        var isListening = _receiver != null && !receiveLocked;
        _rxPlaybackPanel.Opacity = isListening ? 1.0 : 0.52;
        if (!isListening)
        {
            _rxPlayPauseBtn.IsEnabled = false;
            _rxDisconnectBtn.IsEnabled = false;
            _rxHardwareOffset.IsEnabled = false;
            _rxPrevBtn.IsEnabled = false;
            _rxHostPlayBtn.IsEnabled = false;
            _rxNextBtn.IsEnabled = false;
            _rxMuteBtn.IsEnabled = false;
            _rxVolumeSlider.IsEnabled = false;
            _rxProgressSlider.IsEnabled = false;
        }
        else
        {
            _rxPlayPauseBtn.IsEnabled = true;
            _rxDisconnectBtn.IsEnabled = true;
            _rxHardwareOffset.IsEnabled = true;
        }
    }

    async Task RefreshNetworkAsync()
    {
        if (_host.Running || _busy || _receiver != null) return;
        _refresh.IsEnabled = false;
        try
        {
            var selectedNic = (_nic.SelectedItem as LanInterface)?.Address;
            var preferredCapture = (_captureDevice.SelectedItem as AudioDeviceChoice)?.Id ?? _options.CaptureDeviceId;
            var preferredOutput = (_output.SelectedItem as AudioDeviceChoice)?.Id ?? _options.OutputDeviceId;
            var snapshot = await Task.Run(() =>
            {
                var nics = LanInterface.Discover();
                var tailnet = TailnetInterface.Discover();
                var renders = AudioDevices.RenderDevices();
                var inputs = AudioDevices.InputDevices();
                var captures = AudioDevices.CaptureDevices(renders, inputs);
                var defaultId = AudioDevices.DefaultRenderId();
                var virtualCable = AudioDevices.FindVirtualCaptureDevice(renders);
                var chosenCapture = AudioDevices.ResolveCaptureDevice(preferredCapture, renders, inputs);
                var physical = AudioDevices.PhysicalOutputDevices(renders);
                var chosenOutput = AudioDevices.ResolvePhysicalOutput(preferredOutput, renders, defaultId);
                return new { nics, tailnet, virtualCable, captures, chosenCapture, physical, chosenOutput };
            });

            _nic.ItemsSource = snapshot.nics;
            _nic.SelectedItem = snapshot.nics.FirstOrDefault(n => n.Address.Equals(selectedNic)) ?? snapshot.nics.FirstOrDefault();
            _network.Text = snapshot.nics.Count == 0 ? "无可用局域网" : $"{(_nic.SelectedItem as LanInterface)?.Address}";
            _tailnetInterface = snapshot.tailnet;

            _virtualCable = snapshot.virtualCable;
            _updatingOutputs = true;
            try
            {
                _captureDevice.ItemsSource = snapshot.captures;
                _captureDevice.SelectedItem = snapshot.chosenCapture;
                _output.ItemsSource = snapshot.physical;
                _output.SelectedItem = snapshot.chosenOutput;
                _hostPlayback.IsChecked = _options.HostPlayback;
                _remoteControl.IsOn = _options.RemoteControlEnabled;
                _hostHardwareCorrection.Value = _options.HostHardwareCorrectionMs;
                _tailnetEnabled.IsChecked = _options.TailnetEnabled;
            }
            finally { _updatingOutputs = false; }
            UpdateTailnetStatus();

            _volume.Configure(snapshot.chosenOutput?.Id);
            if (snapshot.chosenCapture != null)
            {
                var hostSound = _hostPlayback.IsChecked == true;
                var nextOptions = _options with
                {
                    SyncEnabled = true,
                    HostPlayback = hostSound,
                    CaptureDeviceId = snapshot.chosenCapture.Id,
                    OutputDeviceId = snapshot.chosenOutput?.Id
                };
                _options = nextOptions;
                if (!hostSound || snapshot.chosenOutput != null)
                    await Task.Run(() => { try { nextOptions.Save(); } catch (Exception ex) { AppLog.Write("Save auto audio route", ex); } });
                else
                    _detail.Text = "未检测到可用输出设备";
            }
            else
            {
                _detail.Text = "未检测到虚拟声卡";
            }
            UpdateCaptureHint();
        }
        finally { UpdateModeLockState(); }
    }

    void SetBusy(bool value)
    {
        _busy = value;
        UpdateModeLockState();
    }

    async Task StartAsync()
    {
        if (_busy || _receiver != null || _nic.SelectedItem is not LanInterface nic) return;
        var hostSound = _hostPlayback.IsChecked == true;
        var selectedCaptureId = (_captureDevice.SelectedItem as AudioDeviceChoice)?.Id ?? _options.CaptureDeviceId;
        var selectedOutputId = (_output.SelectedItem as AudioDeviceChoice)?.Id ?? _options.OutputDeviceId;
        var audioCheck = await Task.Run(() =>
        {
            var renders = AudioDevices.RenderDevices();
            var inputs = AudioDevices.InputDevices();
            return new { virtualCable = AudioDevices.FindVirtualCaptureDevice(renders), renders, inputs };
        });
        _virtualCable = audioCheck.virtualCable;
        AudioDeviceChoice chosenCapture;
        try
        {
            chosenCapture = AudioDevices.ValidateRoute(selectedCaptureId, hostSound ? selectedOutputId : null, hostSound, audioCheck.renders, audioCheck.inputs);
        }
        catch (Exception ex)
        {
            _detail.Text = ex.Message;
            UpdateCaptureHint();
            UpdateModeLockState();
            if (_virtualCable == null && string.IsNullOrWhiteSpace(selectedCaptureId)) await DriverGuideAsync();
            return;
        }
        if (_receiver != null) return;
        SetBusy(true);
        try
        {
            var port = double.IsNaN(_port.Value) ? _options.Port : (int)Math.Clamp(_port.Value, 1024, 65535);
            var hwCorrection = double.IsNaN(_hostHardwareCorrection.Value)
                ? _options.HostHardwareCorrectionMs
                : (int)Math.Clamp(_hostHardwareCorrection.Value, 0, 1000);
            var options = _options with
            {
                Name = _name.Text.Trim(),
                Port = port,
                FrameMs = AudioEngine.DefaultFrameMs,
                SyncEnabled = true,
                HostPlayback = hostSound,
                RemoteControlEnabled = _remoteControl.IsOn,
                HostHardwareCorrectionMs = hwCorrection,
                CaptureDeviceId = chosenCapture.Id,
                OutputDeviceId = hostSound ? selectedOutputId : _options.OutputDeviceId,
                TailnetEnabled = _tailnetEnabled.IsChecked == true
            };
            options.Validate();
            await Task.Run(async () => { options.Save(); await _host.StartAsync(options, nic); });
            _options = options;
            if (_host.TailnetActive && !string.IsNullOrWhiteSpace(_host.TailnetAddress))
                _tailnetStatus.Text = $"Tailscale · {_host.TailnetAddress}";
            var fixedOk = _host.FixedAddressAvailable;
            _joinDisplayMode = fixedOk ? JoinDisplayMode.Fixed : JoinDisplayMode.Ipv4;
            SetJoinModeSelection(_joinDisplayMode);
            SyncJoinModeAvailability();
            await RefreshJoinAsync();
            _tray.SetBroadcasting(true);
            _state.Text = "● 正在广播";
            _detail.Text = fixedOk ? "广播已开始" : "固定地址不可用，已自动切换 IPv4";
        }
        catch (Exception ex) { _detail.Text = $"无法开始广播：{ex.Message}"; AppLog.Write("Start failed", ex); }
        finally { SetBusy(false); }
    }

    async Task StopAsync()
    {
        if (_busy && !_exiting) return;
        SetBusy(true);
        try
        {
            await Task.Run(async () => await _host.StopAsync());
            _detail.Text = "广播已停止";
        }
        catch (Exception ex) { _detail.Text = ex.Message; AppLog.Write("Stop failed", ex); }
        finally
        {
            _tray.SetBroadcasting(false);
            _state.Text = "未广播";
            _network.Text = (_nic.SelectedItem as LanInterface)?.Address.ToString() ?? "无可用局域网";
            _joinDisplayMode = JoinDisplayMode.Fixed;
            SetJoinModeSelection(_joinDisplayMode);
            _joinTitle.Text = "扫码加入";
            _qr.Source = null;
            _url.Text = "";
            SetBusy(false);
        }
    }

    async Task TickAsync()
    {
        if (_exiting || _ticking) return;
        _ticking = true;
        try
        {
            var info = _music.Current;
            SetText(_song, string.IsNullOrWhiteSpace(info.Title) ? "等待播放" : info.Title);
            SetText(_artist, info.Artist);
            SetText(_album, info.Album);
            if (info.PositionAvailable && double.IsFinite(info.DurationSeconds) && info.DurationSeconds > 0)
            {
                var pos = EstimateLivePosition(info);
                _hostProgressRow.Visibility = Visibility.Visible;
                _hostProgressBar.Maximum = info.DurationSeconds;
                _hostProgressBar.Value = pos;
                SetText(_hostPositionText, FormatTime(pos));
                SetText(_hostDurationText, FormatTime(info.DurationSeconds));
            }
            else
            {
                _hostProgressRow.Visibility = Visibility.Collapsed;
            }
            if (_coverRevision != info.CoverRevision)
            {
                _coverRevision = info.CoverRevision;
                var art = _coverRevision == null ? null : _music.Cover(_coverRevision);
                _cover.Source = art == null ? null : await DecodeAsync(art.Bytes, 512);
                _coverFallback.Visibility = art == null ? Visibility.Visible : Visibility.Collapsed;
            }
            var volume = _volume.Current;
            _slider.IsEnabled = _receiver == null && volume != null;
            if (volume != null)
            {
                SetText(_speaker, volume.Name);
                if (Stopwatch.GetElapsedTime(_lastInput).TotalMilliseconds > 500)
                {
                    _presenting = true;
                    _slider.Value = Math.Round(volume.Level * 100);
                    _presenting = false;
                    SetText(_percent, volume.Muted ? "静音" : $"{_slider.Value:0}%");
                }
            }
            if (!_busy && _host.Running)
            {
                var snapshot = await Task.Run(() =>
                {
                    var network = _host.NetworkAvailable;
                    var lanAvailable = network || _host.LanAvailable;
                    var tailnetAvailable = network || _host.TailnetAvailable;
                    return new
                    {
                        network,
                        lanAvailable,
                        tailnetAvailable,
                        tailnetActive = _host.TailnetActive,
                        tailnetAddress = _host.TailnetAddress,
                        failure = _host.AudioFailure,
                        count = _host.ConnectedCount,
                        sync = _host.SyncState,
                        address = _host.AddressStatus,
                        rows = ClientDetail.Read(_host.Clients, _host.SyncState?.PlayoutTargetMs ?? 0)
                    };
                });
                if (!snapshot.network || snapshot.failure != null)
                {
                    await StopAsync();
                    _detail.Text = snapshot.failure?.Message ?? (snapshot.lanAvailable && !snapshot.tailnetAvailable ? "Tailscale 网络已断开" : "网络已断开");
                }
                else
                {
                    SetText(_listeners, $"{snapshot.count} 台");
                    SetText(_sync, snapshot.count == 0 ? "无延迟（0 设备）" : $"{snapshot.sync?.TargetMs:0} ms");
                    SetText(_network, snapshot.tailnetActive && !string.IsNullOrWhiteSpace(snapshot.tailnetAddress)
                        ? $"{snapshot.address} · Tailnet {snapshot.tailnetAddress}"
                        : snapshot.address);
                    SyncJoinModeAvailability();
                    PresentClients(snapshot.rows);
                }
            }
            else if (!_host.Running)
            {
                SetText(_listeners, "0 台");
                SetText(_sync, "—");
                PresentClients([]);
            }
            if (_activePage == "receive" || _receiver != null) await TickReceiverAsync();
        }
        catch (Exception ex) { AppLog.Write("Desktop snapshot", ex); }
        finally { _presenting = false; _ticking = false; }
    }

    static void SetText(TextBlock label, string value) { if (label.Text != value) label.Text = value; }

    static async Task<BitmapImage> DecodeAsync(byte[] bytes, int width)
    {
        using var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream.GetOutputStreamAt(0)))
        {
            writer.WriteBytes(bytes);
            await writer.StoreAsync();
        }
        stream.Seek(0);
        var bitmap = new BitmapImage { DecodePixelWidth = width };
        await bitmap.SetSourceAsync(stream);
        return bitmap;
    }

    void Copy(string? url)
    {
        if (url == null) return;
        var data = new DataPackage();
        data.SetText(url);
        Clipboard.SetContent(data);
        _detail.Text = "链接已复制";
    }

    void ShowMain() { AppWindow.Show(); Activate(); UpdateModeLockState(); }

    async Task ExitAsync()
    {
        if (_exiting) return;
        _exiting = true;
        _exitCancel.Cancel();
        _timer.Stop();
        _root.IsHitTestVisible = false;
        try
        {
            await Task.Run(async () =>
            {
                await DisposeReceiverAsync();
                await _host.DisposeAsync();
                _volume.Dispose();
                await _music.DisposeAsync();
            });
        }
        catch (Exception ex) { AppLog.Write("Desktop cleanup", ex); }
        finally
        {
            _appearance.ColorValuesChanged -= AppearanceChanged;
            _tray.Dispose();
            _exitCancel.Dispose();
            Close();
            Application.Current.Exit();
        }
    }

    [DllImport("user32.dll")] static extern uint GetDpiForWindow(nint window);
}

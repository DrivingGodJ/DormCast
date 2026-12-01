using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    readonly Grid _root = new() { Padding = new Thickness(24, 4, 24, 18), RowSpacing = 12, RequestedTheme = ElementTheme.Default };
    readonly TextBlock _state = Label("未广播", 13), _detail = Label("请确保电脑与所有收听设备连接在同一个 Wi-Fi / 局域网中，才能正常发现与收听。", 13), _song = Label("你的音乐，正在这里。", 26), _artist = Label("等待播放器提供歌曲信息", 16), _album = Label("", 13), _capture = Label("开启广播后自动通过虚拟声卡采集", 13), _network = Label("检查局域网…", 13), _listeners = Label("0 台设备", 22), _sync = Label("等待设备测量", 22), _speaker = Label("正在连接实际扬声器", 13), _percent = Label("—", 16), _virtualStatus = Label("正在检测虚拟声卡…", 13);
    readonly StackPanel _clientCards = new() { Spacing = 12 };
    readonly Image _cover = new() { Width = 164, Height = 164, Stretch = Stretch.UniformToFill }, _qr = new() { Width = 176, Height = 176, Stretch = Stretch.Uniform };
    readonly TextBlock _coverFallback = Label("◉", 58);
    readonly TextBox _name = new() { Header = "广播名称" }, _audioQuality = new() { Header = "音频品质（固定）", Text = "20ms · 256kbps 高音质", IsReadOnly = true }, _url = new() { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, AcceptsReturn = true, MinHeight = 52, Text = "开始后显示可收藏的固定网址" };
    readonly ComboBox _nic = new() { Header = "局域网卡", HorizontalAlignment = HorizontalAlignment.Stretch }, _captureDevice = new() { Header = "采集设备（虚拟声卡 / MIXLINE 等输入）", HorizontalAlignment = HorizontalAlignment.Stretch }, _output = new() { Header = "真实输出设备（本机扬声器 / 耳机）", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly CheckBox _hostPlayback = new() { Content = "电脑本机发声（开启时强制与所有设备统一同步）", IsChecked = true };
    readonly NumberBox _port = new() { Header = "端口", Minimum = 1024, Maximum = 65535, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
    readonly Slider _slider = new() { Minimum = 0, Maximum = 100, StepFrequency = 1, IsEnabled = false };
    readonly RadioButtons _joinMode = new() { Header = "接入方式（同时可用）", MaxColumns = 2, Items = { "mDNS 固定", "IPv4 兼容" }, SelectedIndex = 0, IsEnabled = false };
    readonly TextBlock _joinHint = Label("所有设备必须连接在同一个 Wi-Fi / 局域网中才能使用。默认显示固定链接，手机打不开时可切 IPv4 兼容。", 12);
    readonly TextBlock _clientTip = Label("安卓手机与 Windows 电脑推荐下载客户端（原生时间轴引擎，同步更准、后台更稳）；其他设备扫码直接用网页收听。", 12);
    readonly Button _start = ActionButton("开始广播", true), _copy = ActionButton("复制当前链接"), _settings = ActionButton("同步设置"), _refresh = ActionButton("刷新网卡与设备"), _update = ActionButton("检查更新"), _driverHelp = ActionButton("查看虚拟声卡安装指引");
    readonly Button _downloadApk = ActionButton("下载安卓 APK"), _downloadExe = ActionButton("下载 Windows EXE");
    readonly Button _tabBroadcast = NavButton("◉  广播主机", true), _tabReceive = NavButton("♪  接收收听");
    ScrollViewer _broadcastScroll = null!, _receiveScroll = null!;

    // Receiver root page controls
    readonly TextBox _rxUrlInput = new() { PlaceholderText = "粘贴主机完整加入链接（含 #join=...）", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly Button _rxConnectBtn = ActionButton("连接并收听", true), _rxRefreshLanBtn = ActionButton("刷新局域网探测");
    readonly StackPanel _rxSavedList = new() { Spacing = 8 }, _rxDiscoveredList = new() { Spacing = 8 };
    readonly TextBlock _rxLanHint = Label("正在扫描同一 Wi-Fi 下的宿舍之音主机…", 12);
    readonly Image _rxCover = new() { Width = 148, Height = 148, Stretch = Stretch.UniformToFill };
    readonly TextBlock _rxCoverFallback = Label("◉", 52);
    readonly TextBlock _rxState = Label("未连接房间", 14), _rxSong = Label("选择或扫码加入主机广播", 24), _rxArtist = Label("连接后使用原生时间轴引擎超低抖动同步播放", 15), _rxAlbum = Label("", 13), _rxSyncDetail = Label("等待连接局域网主机。", 13);
    readonly TextBlock _rxTargetText = Label("—", 18), _rxRttText = Label("—", 18), _rxBufferText = Label("—", 18), _rxErrorText = Label("—", 18);
    readonly ComboBox _rxOutputCombo = new() { Header = "接收输出设备（本机扬声器 / 耳机）", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly NumberBox _rxHardwareOffset = new() { Header = "额外硬件校准（ms）", Minimum = 0, Maximum = 1000, Value = 0, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
    readonly Button _rxPlayPauseBtn = ActionButton("暂停本机收听", true), _rxDisconnectBtn = ActionButton("断开房间");
    readonly Button _rxPrevBtn = ActionButton("上一首"), _rxHostPlayBtn = ActionButton("播放 / 暂停"), _rxNextBtn = ActionButton("下一首"), _rxMuteBtn = ActionButton("静音");
    readonly Slider _rxVolumeSlider = new() { Minimum = 0, Maximum = 100, StepFrequency = 1, Value = 50, IsEnabled = false };
    readonly TextBlock _rxVolumeText = Label("—", 14), _rxRemoteFeedback = Label("连接后可远程控制主机播放、切歌与音量", 12);

    static SolidColorBrush Brush(byte r, byte g, byte b) => new(ColorHelper.FromArgb(255, r, g, b));
    static TextBlock Label(string text, double size) => new() { Text = text, FontSize = size, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    static StackPanel Stack(params UIElement[] children) { var panel = new StackPanel { Spacing = 12 }; foreach (var child in children) panel.Children.Add(child); return panel; }
    static Button ActionButton(string text, bool primary = false) => new() { Content = text, MinHeight = 40, Padding = new Thickness(16, 8, 16, 8), Background = primary ? Brush(201, 243, 127) : Brush(40, 48, 41), Foreground = primary ? Brush(19, 32, 14) : Brush(236, 243, 231), CornerRadius = new CornerRadius(8) };
    static Button NavButton(string text, bool active = false) => new() { Content = text, MinHeight = 46, FontSize = 15, Padding = new Thickness(14, 10, 14, 10), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, Background = active ? Brush(201, 243, 127) : new SolidColorBrush(Colors.Transparent), Foreground = active ? Brush(19, 32, 14) : Brush(236, 243, 231), CornerRadius = new CornerRadius(10) };
    static HyperlinkButton WebLink(string text, string url) => new() { Content = text, NavigateUri = new Uri(url), Padding = new Thickness(4, 2, 4, 2) };
    static Border Card(UIElement child) => new() { Tag = "card", Child = child, Padding = new Thickness(20), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(16) };
    static Grid Columns(params double[] stars) { var grid = new Grid { ColumnSpacing = 16 }; foreach (var star in stars) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(star, GridUnitType.Star) }); return grid; }
    static void Cell(Grid grid, FrameworkElement child, int column) { Grid.SetColumn(child, column); grid.Children.Add(child); }

    void BuildLayout()
    {
        _root.Background = new SolidColorBrush(Colors.Transparent);
        _root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var titlebar = new Grid { Height = 32, Background = new SolidColorBrush(Colors.Transparent), Margin = new Thickness(-24, 0, -24, 0), Padding = new Thickness(24, 0, 140, 0) };
        titlebar.Children.Add(Label("宿舍之音  ·  DormCast", 12));
        _root.Children.Add(titlebar);
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(titlebar);

        // Main shell: Left vertical navigation rail + Right workspace
        var shell = new Grid { ColumnSpacing = 20 };
        shell.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(196) });
        shell.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetRow(shell, 1);
        _root.Children.Add(shell);

        var sidebarGrid = new Grid { RowSpacing = 12 };
        sidebarGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        sidebarGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        sidebarGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var brandTitle = Label("宿舍之音", 22);
        brandTitle.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        var brandPanel = new StackPanel { Spacing = 4 };
        brandPanel.Children.Add(brandTitle);
        brandPanel.Children.Add(Label("DORMCAST  /  局域网音频", 11));
        brandPanel.Children.Add(_state);
        Grid.SetRow(brandPanel, 0);
        sidebarGrid.Children.Add(brandPanel);

        var navPanel = new StackPanel { Spacing = 8, Margin = new Thickness(0, 14, 0, 0) };
        navPanel.Children.Add(_tabBroadcast);
        navPanel.Children.Add(_tabReceive);
        Grid.SetRow(navPanel, 1);
        sidebarGrid.Children.Add(navPanel);

        var exit = ActionButton("退出程序");
        exit.Click += async (_, _) => await ExitAsync();
        _settings.HorizontalAlignment = HorizontalAlignment.Stretch;
        _update.HorizontalAlignment = HorizontalAlignment.Stretch;
        exit.HorizontalAlignment = HorizontalAlignment.Stretch;
        var utilityPanel = new StackPanel { Spacing = 8, VerticalAlignment = VerticalAlignment.Bottom };
        utilityPanel.Children.Add(_settings);
        utilityPanel.Children.Add(_update);
        utilityPanel.Children.Add(exit);
        Grid.SetRow(utilityPanel, 2);
        sidebarGrid.Children.Add(utilityPanel);

        var sidebar = new Border { Tag = "sidebar", Child = sidebarGrid, Padding = new Thickness(16), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(16) };
        Cell(shell, sidebar, 0);

        var workspace = new Grid { RowSpacing = 10 };
        workspace.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        workspace.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Cell(shell, workspace, 1);

        // Broadcast root page: balanced 2-column Bento top + full-width device config & details
        var content = new StackPanel { Spacing = 16 };
        var hero = Columns(1.3, 1);

        // Left column: Card 1 (Now playing & Volume) + Card 2 (Broadcast status, NIC refresh & Start)
        var volumeHeader = Columns(1, 0.25);
        Cell(volumeHeader, Label("系统与广播音量", 17), 0);
        _percent.HorizontalAlignment = HorizontalAlignment.Right;
        Cell(volumeHeader, _percent, 1);
        AutomationProperties.SetName(_slider, "系统与广播统一音量");

        var coverBox = new Grid { Width = 164, Height = 164, Background = Brush(38, 49, 40), CornerRadius = new CornerRadius(12) };
        _coverFallback.HorizontalAlignment = HorizontalAlignment.Center;
        coverBox.Children.Add(_coverFallback);
        coverBox.Children.Add(_cover);

        var music = new Grid { ColumnSpacing = 20 };
        music.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        music.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Cell(music, coverBox, 0);
        _song.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        Cell(music, Stack(Label("主机正在播放", 12), _song, _artist, _album), 1);

        var playerCard = Card(Stack(music, _capture, volumeHeader, _slider, _speaker));

        var statusMetrics = Columns(1, 1);
        Cell(statusMetrics, Stack(Label("正在收听", 13), _listeners), 0);
        Cell(statusMetrics, Stack(Label("统一延迟目标", 13), _sync), 1);

        var netRow = new Grid { ColumnSpacing = 12 };
        netRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        netRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Cell(netRow, _network, 0);
        Cell(netRow, _refresh, 1);

        _start.HorizontalAlignment = HorizontalAlignment.Stretch;
        _start.FontSize = 18;
        _start.MinHeight = 52;
        var controlCard = Card(Stack(statusMetrics, netRow, _start));

        var leftCol = new StackPanel { Spacing = 16 };
        leftCol.Children.Add(playerCard);
        leftCol.Children.Add(controlCard);
        Cell(hero, leftCol, 0);

        // Right column: Card 1 (QR & join URL) + Card 2 (Client downloads)
        AutomationProperties.SetName(_joinMode, "链接与二维码的展示方式，两种接入方式始终同时有效");
        _copy.HorizontalAlignment = HorizontalAlignment.Stretch;
        var qrCard = Card(Stack(
            Label("扫码，一起听", 20),
            _joinMode,
            new Border { Child = _qr, Background = Brush(255, 255, 255), CornerRadius = new CornerRadius(8), Padding = new Thickness(8), HorizontalAlignment = HorizontalAlignment.Center },
            _url,
            _copy,
            _joinHint));

        var downloadButtons = Columns(1, 1);
        _downloadApk.HorizontalAlignment = HorizontalAlignment.Stretch;
        _downloadExe.HorizontalAlignment = HorizontalAlignment.Stretch;
        Cell(downloadButtons, _downloadApk, 0);
        Cell(downloadButtons, _downloadExe, 1);
        var downloadLinks = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center };
        downloadLinks.Children.Add(WebLink("安卓 APK 直链", "https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.3/DormCast-Receiver-0.8.3.apk"));
        downloadLinks.Children.Add(WebLink("Windows EXE 直链", "https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.3/DormCast-0.8.3-Setup-x64.exe"));
        downloadLinks.Children.Add(WebLink("全部版本", "https://github.com/DrivingGodJ/DormCast/releases/latest"));
        var clientCard = Card(Stack(Label("推荐下载专用客户端", 15), _clientTip, downloadButtons, downloadLinks));

        var rightCol = new StackPanel { Spacing = 16 };
        rightCol.Children.Add(qrCard);
        rightCol.Children.Add(clientCard);
        Cell(hero, rightCol, 1);

        content.Children.Add(hero);

        var config = Columns(1.2, 1.5, 0.7, 1.15);
        Cell(config, _name, 0); Cell(config, _nic, 1); Cell(config, _port, 2); Cell(config, _audioQuality, 3);
        _driverHelp.Visibility = Visibility.Collapsed;
        var audioRow = Columns(1, 1);
        Cell(audioRow, _captureDevice, 0); Cell(audioRow, _output, 1);
        var hostAudioRow = Columns(1, 1);
        var virtualPanel = Stack(_virtualStatus, _driverHelp); virtualPanel.VerticalAlignment = VerticalAlignment.Center;
        _hostPlayback.VerticalAlignment = VerticalAlignment.Center;
        Cell(hostAudioRow, _hostPlayback, 0); Cell(hostAudioRow, virtualPanel, 1);
        content.Children.Add(Card(Stack(config, audioRow, hostAudioRow)));

        var diagnostics = ActionButton("导出诊断");
        diagnostics.Click += async (_, _) => await SaveDiagnosticsAsync();
        content.Children.Add(new Expander { Header = "设备与同步详情", HorizontalAlignment = HorizontalAlignment.Stretch, Content = Stack(_clientCards, Label("基础路径、播放时间线和偏差均为软件估计；浏览器输出值不一定包含后台媒体和蓝牙的额外缓冲。", 12), diagnostics) });

        _broadcastScroll = new ScrollViewer { Content = content, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
        Grid.SetRow(_broadcastScroll, 0);
        workspace.Children.Add(_broadcastScroll);

        // Receive root page (Native Timeline Engine): Top discovery card + balanced 2-column player/metrics
        var rxContent = new StackPanel { Spacing = 16 };
        var rxUrlRow = new Grid { ColumnSpacing = 12 };
        rxUrlRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        rxUrlRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Cell(rxUrlRow, _rxUrlInput, 0); Cell(rxUrlRow, _rxConnectBtn, 1);
        var rxLists = Columns(1, 1);
        var lanHeader = new Grid { ColumnSpacing = 8 };
        lanHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        lanHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Cell(lanHeader, Label("局域网自动发现主机", 15), 0); Cell(lanHeader, _rxRefreshLanBtn, 1);
        Cell(rxLists, Stack(Label("已保存的广播房间", 15), _rxSavedList), 0);
        Cell(rxLists, Stack(lanHeader, _rxLanHint, _rxDiscoveredList), 1);
        rxContent.Children.Add(Card(Stack(Label("连接局域网广播（原生时间轴接收引擎）", 20), Label("与主机保持在同一个 Wi-Fi / 局域网中，直接接收 Opus 源时间轴，实现毫秒级时钟锁定与超低抖动同步。", 12), rxUrlRow, rxLists)));

        var rxPlayerCols = Columns(1.25, 1);
        var rxCoverBox = new Grid { Width = 148, Height = 148, Background = Brush(38, 49, 40), CornerRadius = new CornerRadius(12) };
        _rxCoverFallback.HorizontalAlignment = HorizontalAlignment.Center; rxCoverBox.Children.Add(_rxCoverFallback); rxCoverBox.Children.Add(_rxCover);
        var rxMusic = new Grid { ColumnSpacing = 20 };
        rxMusic.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rxMusic.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _rxSong.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        Cell(rxMusic, rxCoverBox, 0);
        Cell(rxMusic, Stack(_rxState, _rxSong, _rxArtist, _rxAlbum), 1);
        var rxPlayActions = Columns(1.2, 1);
        _rxPlayPauseBtn.HorizontalAlignment = HorizontalAlignment.Stretch; _rxDisconnectBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        _rxPlayPauseBtn.IsEnabled = false; _rxDisconnectBtn.IsEnabled = false;
        Cell(rxPlayActions, _rxPlayPauseBtn, 0); Cell(rxPlayActions, _rxDisconnectBtn, 1);
        var rxDeviceRow = Columns(1.3, 0.7);
        Cell(rxDeviceRow, _rxOutputCombo, 0); Cell(rxDeviceRow, _rxHardwareOffset, 1);
        Cell(rxPlayerCols, Card(Stack(rxMusic, rxPlayActions, rxDeviceRow)), 0);

        var rxTelemetry = Columns(1, 1);
        Cell(rxTelemetry, Stack(Label("统一延迟目标", 12), _rxTargetText, Label("WASAPI 输出缓冲", 12), _rxBufferText), 0);
        Cell(rxTelemetry, Stack(Label("时钟校时 RTT", 12), _rxRttText, Label("实时对齐偏差", 12), _rxErrorText), 1);
        var rxMetricsCard = Card(Stack(Label("同步与时间轴指标", 18), _rxSyncDetail, rxTelemetry));

        var rxTransport = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        _rxPrevBtn.IsEnabled = _rxHostPlayBtn.IsEnabled = _rxNextBtn.IsEnabled = _rxMuteBtn.IsEnabled = false;
        rxTransport.Children.Add(_rxPrevBtn); rxTransport.Children.Add(_rxHostPlayBtn); rxTransport.Children.Add(_rxNextBtn); rxTransport.Children.Add(_rxMuteBtn);
        var rxVolRow = new Grid { ColumnSpacing = 10 };
        rxVolRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        rxVolRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _rxVolumeSlider.VerticalAlignment = VerticalAlignment.Center;
        Cell(rxVolRow, _rxVolumeSlider, 0);
        Cell(rxVolRow, _rxVolumeText, 1);
        var rxRemoteCard = Card(Stack(Label("主机远程控制", 16), rxTransport, rxVolRow, _rxRemoteFeedback));

        var rxRightCol = new StackPanel { Spacing = 16 };
        rxRightCol.Children.Add(rxMetricsCard);
        rxRightCol.Children.Add(rxRemoteCard);
        Cell(rxPlayerCols, rxRightCol, 1);
        rxContent.Children.Add(rxPlayerCols);

        _receiveScroll = new ScrollViewer { Content = rxContent, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, Visibility = Visibility.Collapsed };
        Grid.SetRow(_receiveScroll, 0);
        workspace.Children.Add(_receiveScroll);

        Grid.SetRow(_detail, 1);
        workspace.Children.Add(_detail);

        _root.SizeChanged += (_, _) =>
        {
            var size = _root.ActualWidth < 1050 ? 136 : 164;
            if (_cover.Width != size) _cover.Width = _cover.Height = coverBox.Width = coverBox.Height = size;
        };
    }
}

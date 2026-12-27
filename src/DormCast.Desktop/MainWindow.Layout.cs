using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    readonly Grid _root = new() { RequestedTheme = ElementTheme.Default };
    readonly TextBlock _titlebarLabel = Label("宿舍之音 · DormCast", 12);
    readonly NavigationView _nav = new()
    {
        PaneDisplayMode = NavigationViewPaneDisplayMode.Left,
        IsPaneToggleButtonVisible = true,
        OpenPaneLength = 216,
        CompactPaneLength = 48,
        IsBackButtonVisible = NavigationViewBackButtonVisible.Collapsed,
        IsSettingsVisible = false,
        IsTitleBarAutoPaddingEnabled = false
    };
    readonly NavigationViewItem _navBroadcast = new() { Content = "广播", Tag = "broadcast", Icon = new FontIcon { Glyph = "\uE701" } };
    readonly NavigationViewItem _navReceive = new() { Content = "接收", Tag = "receive", Icon = new FontIcon { Glyph = "\uE7F6" } };
    readonly NavigationViewItem _navAbout = new() { Content = "关于", Tag = "about", Icon = new FontIcon { Glyph = "\uE946" } };
    readonly Grid _pageHost = new() { Padding = new Thickness(24, 16, 24, 14), RowSpacing = 10 };

    // Shared bottom status line
    readonly TextBlock _detail = Label("就绪", 12);

    // Broadcast page controls
    readonly Border _broadcastLockNotice = NoticeBanner("接收中，广播已禁用");
    readonly StackPanel _broadcastPageContent = new() { Spacing = 16 };
    readonly TextBlock _state = Label("未广播", 14);
    readonly TextBlock _song = Label("等待播放", 24);
    readonly TextBlock _artist = Label("", 15);
    readonly TextBlock _album = Label("", 13);
    readonly TextBlock _hostPositionText = Label("--:--", 12);
    readonly TextBlock _hostDurationText = Label("--:--", 12);
    readonly ProgressBar _hostProgressBar = new() { Minimum = 0, Maximum = 100, Value = 0, VerticalAlignment = VerticalAlignment.Center };
    Grid _hostProgressRow = null!;
    readonly TextBlock _network = Label("检测网络…", 12);
    readonly TextBlock _listeners = Label("0 台", 22);
    readonly TextBlock _sync = Label("—", 22);
    readonly TextBlock _speaker = Label("输出设备未连接", 12);
    readonly TextBlock _percent = Label("—", 15);
    readonly TextBlock _virtualStatus = Label("正在检测虚拟声卡…", 13);
    readonly CheckBox _tailnetEnabled = new() { Content = "启用 Tailnet · 可访问的设备可直接加入", IsChecked = false };
    readonly TextBlock _tailnetStatus = Label("正在检测 Tailscale…", 13);
    readonly StackPanel _clientCards = new() { Spacing = 12 };
    readonly Image _cover = new() { Width = 148, Height = 148, Stretch = Stretch.UniformToFill };
    readonly Image _qr = new() { Width = 164, Height = 164, Stretch = Stretch.Uniform };
    readonly TextBlock _coverFallback = Label("◉", 52);
    readonly TextBox _name = new() { Header = "广播名称" };
    readonly TextBox _url = new() { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MinHeight = 36, PlaceholderText = "开始广播后显示链接" };
    readonly ComboBox _output = new() { Header = "输出设备", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly ToggleSwitch _remoteControl = new() { Header = "允许接收端控制", OnContent = "开启", OffContent = "关闭", IsOn = true };
    readonly ComboBox _captureDevice = new() { Header = "采集设备", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly CheckBox _hostPlayback = new() { Content = "电脑本机发声", IsChecked = true };
    readonly NumberBox _hostHardwareCorrection = new() { Header = "主机硬件延迟校正 (ms)", Minimum = 0, Maximum = 1000, Value = 0, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
    readonly ComboBox _nic = new() { Header = "局域网卡", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly NumberBox _port = new() { Header = "端口", Minimum = 1024, Maximum = 65535, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
    readonly Slider _slider = new() { Minimum = 0, Maximum = 100, StepFrequency = 1, IsEnabled = false };
    readonly RadioButton _joinModeMdns = new() { Content = "固定地址", MinWidth = 0 };
    readonly RadioButton _joinModeIpv4 = new() { Content = "IPv4", MinWidth = 0 };
    readonly TextBlock _joinTitle = SectionTitle("扫码加入");
    readonly RadioButton _joinModeTailnet = new() { Content = "Tailnet", IsEnabled = false, MinWidth = 0 };
    readonly RadioButtons _joinMode = new() { MaxColumns = 3, IsEnabled = false };
    readonly Button _start = ActionButton("开始广播", true);
    readonly Button _copy = ActionButton("复制链接");
    readonly Button _refresh = ActionButton("刷新网卡与设备");
    readonly Button _driverHelp = ActionButton("安装虚拟声卡");
    readonly Button _downloadApk = ActionButton("下载安卓 APK");
    readonly Button _downloadExe = ActionButton("下载 Windows EXE");
    readonly Button _diagnosticsBtn = ActionButton("导出诊断");

    // Receive page controls
    readonly Border _rxLockNotice = NoticeBanner("广播中，接收已禁用");
    readonly StackPanel _rxPageContent = new() { Spacing = 16 };
    Border _rxDiscoveryCard = null!;
    Grid _rxPlaybackPanel = null!;
    readonly TextBox _rxUrlInput = new() { PlaceholderText = "输入主机地址或链接", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly Button _rxConnectBtn = ActionButton("连接", true);
    readonly Button _rxRefreshLanBtn = ActionButton("刷新");
    readonly StackPanel _rxDiscoveredList = new() { Spacing = 8 };
    readonly TextBlock _rxLanHint = Label("正在扫描…", 12);
    readonly Image _rxCover = new() { Width = 140, Height = 140, Stretch = Stretch.UniformToFill };
    readonly TextBlock _rxCoverFallback = Label("◉", 48);
    readonly TextBlock _rxState = Label("未连接", 13);
    readonly TextBlock _rxSong = Label("未收听", 22);
    readonly TextBlock _rxArtist = Label("", 14);
    readonly TextBlock _rxAlbum = Label("", 12);
    readonly TextBlock _rxSyncDetail = Label("未连接", 12);
    readonly TextBlock _rxTargetText = Label("—", 18);
    readonly TextBlock _rxRttText = Label("—", 18);
    readonly TextBlock _rxBufferText = Label("—", 18);
    readonly TextBlock _rxErrorText = Label("—", 18);
    readonly NumberBox _rxHardwareOffset = new() { Header = "硬件校准 (ms)", Minimum = 0, Maximum = 1000, Value = 0, IsEnabled = false, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
    readonly Button _rxPlayPauseBtn = ActionButton("暂停", true);
    readonly Button _rxDisconnectBtn = ActionButton("断开");
    readonly Button _rxPrevBtn = ActionButton("上一首");
    readonly Button _rxHostPlayBtn = ActionButton("播放 / 暂停");
    readonly Button _rxNextBtn = ActionButton("下一首");
    readonly Button _rxMuteBtn = ActionButton("静音");
    readonly Slider _rxProgressSlider = new() { Minimum = 0, Maximum = 100, StepFrequency = 1, Value = 0, IsEnabled = false, IsThumbToolTipEnabled = false, VerticalAlignment = VerticalAlignment.Center };
    readonly TextBlock _rxPositionText = Label("--:--", 12);
    readonly TextBlock _rxDurationText = Label("--:--", 12);
    readonly Slider _rxVolumeSlider = new() { Minimum = 0, Maximum = 100, StepFrequency = 1, Value = 50, IsEnabled = false };
    readonly TextBlock _rxVolumeText = Label("—", 14);
    readonly TextBlock _rxRemoteFeedback = Label("", 12);

    // About page controls
    readonly TextBlock _aboutUpdateStatus = Label("点击检查新版本", 13);
    readonly Button _update = ActionButton("检查更新");
    readonly Button _aboutInstallUpdateBtn = ActionButton("立即更新", true);
    readonly Button _exitBtn = ActionButton("退出程序");

    ScrollViewer _broadcastScroll = null!, _receiveScroll = null!, _aboutScroll = null!;

    static SolidColorBrush Brush(byte r, byte g, byte b) => new(ColorHelper.FromArgb(255, r, g, b));
    static TextBlock Label(string text, double size) => new() { Text = text, FontSize = size, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    static TextBlock SectionTitle(string text) => new() { Text = text, FontSize = 16, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    static StackPanel Stack(params UIElement[] children) { var panel = new StackPanel { Spacing = 12 }; foreach (var child in children) panel.Children.Add(child); return panel; }
    static Button ActionButton(string text, bool primary = false) => new() { Content = text, MinHeight = 38, Padding = new Thickness(14, 7, 14, 7), Background = primary ? Brush(201, 243, 127) : Brush(40, 48, 41), Foreground = primary ? Brush(19, 32, 14) : Brush(236, 243, 231), CornerRadius = new CornerRadius(8) };
    static HyperlinkButton WebLink(string text, string url) => new() { Content = text, NavigateUri = new Uri(url), Padding = new Thickness(4, 2, 4, 2) };
    static Border Card(UIElement child) => new() { Tag = "card", Child = child, Padding = new Thickness(20), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(14) };
    static Border NoticeBanner(string text) => new() { Tag = "notice", Visibility = Visibility.Collapsed, Padding = new Thickness(14, 10, 14, 10), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Child = Label(text, 13) };
    static Grid Columns(params double[] stars) { var grid = new Grid { ColumnSpacing = 16 }; foreach (var star in stars) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(star, GridUnitType.Star) }); return grid; }
    static void Cell(Grid grid, FrameworkElement child, int column) { Grid.SetColumn(child, column); grid.Children.Add(child); }

    static Grid RowSplit(FrameworkElement left, FrameworkElement right, double spacing = 12)
    {
        var grid = new Grid { ColumnSpacing = spacing };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Cell(grid, left, 0);
        Cell(grid, right, 1);
        return grid;
    }

    void BuildLayout()
    {
        _root.Background = new SolidColorBrush(Colors.Transparent);
        _root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var titlebar = new Grid
        {
            Height = 32,
            Background = new SolidColorBrush(Colors.Transparent),
            Padding = new Thickness(16, 0, 140, 0)
        };
        titlebar.Children.Add(_titlebarLabel);
        Grid.SetRow(titlebar, 0);
        _root.Children.Add(titlebar);
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(titlebar);

        _nav.MenuItems.Add(_navBroadcast);
        _nav.MenuItems.Add(_navReceive);
        _nav.FooterMenuItems.Add(_navAbout);

        _pageHost.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _pageHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _nav.Content = _pageHost;

        Grid.SetRow(_nav, 1);
        _root.Children.Add(_nav);

        _joinMode.Items.Add(_joinModeMdns);
        _joinMode.Items.Add(_joinModeIpv4);
        _joinMode.Items.Add(_joinModeTailnet);
        _joinMode.SelectedIndex = 0;

        var coverBox = BuildBroadcastPage();
        BuildReceivePage();
        BuildAboutPage();

        Grid.SetRow(_detail, 1);
        _pageHost.Children.Add(_detail);

        _root.SizeChanged += (_, _) =>
        {
            var size = _root.ActualWidth < 1050 ? 128 : 148;
            if (_cover.Width != size) _cover.Width = _cover.Height = coverBox.Width = coverBox.Height = size;
        };
    }

    Grid BuildBroadcastPage()
    {
        // Top 2-column Bento
        var hero = Columns(1.25, 1);

        // Left column: Card 1 (播放与音量) + Card 2 (广播控制)
        var coverBox = new Grid { Width = 148, Height = 148, Background = Brush(38, 49, 40), CornerRadius = new CornerRadius(12) };
        _coverFallback.HorizontalAlignment = HorizontalAlignment.Center;
        coverBox.Children.Add(_coverFallback);
        coverBox.Children.Add(_cover);

        var music = new Grid { ColumnSpacing = 18 };
        music.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        music.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Cell(music, coverBox, 0);
        _song.FontWeight = FontWeights.SemiBold;
        Cell(music, Stack(_song, _artist, _album), 1);

        _percent.HorizontalAlignment = HorizontalAlignment.Right;
        var volumeHeader = RowSplit(Label("音量", 15), _percent);
        AutomationProperties.SetName(_slider, "音量");

        _hostProgressRow = new Grid { ColumnSpacing = 10, Visibility = Visibility.Collapsed };
        _hostProgressRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _hostProgressRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _hostProgressRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Cell(_hostProgressRow, _hostPositionText, 0);
        Cell(_hostProgressRow, _hostProgressBar, 1);
        Cell(_hostProgressRow, _hostDurationText, 2);

        var playerCard = Card(Stack(music, _hostProgressRow, volumeHeader, _slider, _speaker));

        _state.FontWeight = FontWeights.SemiBold;
        var controlHeader = RowSplit(_state, _network);
        var statusMetrics = Columns(1, 1);
        Cell(statusMetrics, Stack(Label("收听设备", 12), _listeners), 0);
        Cell(statusMetrics, Stack(Label("延迟目标", 12), _sync), 1);

        _start.HorizontalAlignment = HorizontalAlignment.Stretch;
        _start.FontSize = 17;
        _start.MinHeight = 48;
        var controlCard = Card(Stack(controlHeader, statusMetrics, _start));

        var leftCol = new StackPanel { Spacing = 16 };
        leftCol.Children.Add(playerCard);
        leftCol.Children.Add(controlCard);
        Cell(hero, leftCol, 0);

        // Right column: 扫码加入 card
        AutomationProperties.SetName(_joinMode, "链接模式");
        var qrHeader = Stack(_joinTitle, _joinMode);
        _copy.HorizontalAlignment = HorizontalAlignment.Stretch;

        var downloadButtons = Columns(1, 1);
        _downloadApk.HorizontalAlignment = HorizontalAlignment.Stretch;
        _downloadExe.HorizontalAlignment = HorizontalAlignment.Stretch;
        Cell(downloadButtons, _downloadApk, 0);
        Cell(downloadButtons, _downloadExe, 1);

        var downloadLinks = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center };
        downloadLinks.Children.Add(WebLink("APK 直链", "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-Receiver-0.9.5.apk"));
        downloadLinks.Children.Add(WebLink("EXE 直链", "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-0.9.5-Setup-x64.exe"));
        downloadLinks.Children.Add(WebLink("全部版本", "https://github.com/DrivingGodJ/DormCast/releases/latest"));

        var qrCard = Card(Stack(
            qrHeader,
            new Border { Child = _qr, Background = Brush(255, 255, 255), CornerRadius = new CornerRadius(10), Padding = new Thickness(8), HorizontalAlignment = HorizontalAlignment.Center },
            _url,
            _copy,
            downloadButtons,
            downloadLinks));
        Cell(hero, qrCard, 1);

        _broadcastPageContent.Children.Add(hero);

        // Middle 设置 card (EXACTLY 3 options for ordinary users)
        var settingsRow = Columns(1, 1.3, 0.85);
        Cell(settingsRow, _name, 0);
        Cell(settingsRow, _output, 1);
        Cell(settingsRow, _remoteControl, 2);
        _broadcastPageContent.Children.Add(Card(Stack(SectionTitle("设置"), settingsRow)));

        // Collapsible 高级选项 Expander (collapsed by default)
        var advAudioRow = Columns(1.3, 0.8, 0.9);
        _hostPlayback.VerticalAlignment = VerticalAlignment.Bottom;
        _hostPlayback.Margin = new Thickness(0, 0, 0, 4);
        Cell(advAudioRow, _captureDevice, 0);
        Cell(advAudioRow, _hostPlayback, 1);
        Cell(advAudioRow, _hostHardwareCorrection, 2);

        var advNetRow = Columns(1.35, 0.75, 0.9);
        _refresh.VerticalAlignment = VerticalAlignment.Bottom;
        _refresh.HorizontalAlignment = HorizontalAlignment.Stretch;
        Cell(advNetRow, _nic, 0);
        Cell(advNetRow, _port, 1);
        Cell(advNetRow, _refresh, 2);

        _tailnetEnabled.VerticalAlignment = VerticalAlignment.Center;
        _tailnetStatus.HorizontalAlignment = HorizontalAlignment.Right;
        _tailnetStatus.VerticalAlignment = VerticalAlignment.Center;
        var advTailnetRow = RowSplit(_tailnetEnabled, _tailnetStatus);

        _driverHelp.Visibility = Visibility.Collapsed;
        var virtualRow = RowSplit(_virtualStatus, _driverHelp);
        var detailsHeader = RowSplit(Label("设备与同步详情", 14), _diagnosticsBtn);

        var advancedExpander = new Expander
        {
            Header = "高级选项",
            IsExpanded = false,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = Stack(advAudioRow, advNetRow, advTailnetRow, virtualRow, detailsHeader, _clientCards)
        };
        _broadcastPageContent.Children.Add(advancedExpander);

        var outer = new StackPanel { Spacing = 12, Padding = new Thickness(0, 0, 8, 8) };
        outer.Children.Add(_broadcastLockNotice);
        outer.Children.Add(_broadcastPageContent);

        _broadcastScroll = new ScrollViewer
        {
            Content = outer,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        Grid.SetRow(_broadcastScroll, 0);
        _pageHost.Children.Add(_broadcastScroll);
        return coverBox;
    }

    void BuildReceivePage()
    {
        var lanHeader = RowSplit(SectionTitle("发现广播"), _rxRefreshLanBtn);
        var manualRow = RowSplit(_rxUrlInput, _rxConnectBtn, 10);
        _rxDiscoveryCard = Card(Stack(lanHeader, _rxLanHint, _rxDiscoveredList, manualRow));
        _rxPageContent.Children.Add(_rxDiscoveryCard);

        _rxPlaybackPanel = Columns(1.2, 1);
        _rxPlaybackPanel.Opacity = 0.52;

        // Left card: playback info, pause/disconnect, hardware offset
        var rxCoverBox = new Grid { Width = 140, Height = 140, Background = Brush(38, 49, 40), CornerRadius = new CornerRadius(12) };
        _rxCoverFallback.HorizontalAlignment = HorizontalAlignment.Center;
        rxCoverBox.Children.Add(_rxCoverFallback);
        rxCoverBox.Children.Add(_rxCover);

        var rxMusic = new Grid { ColumnSpacing = 18 };
        rxMusic.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rxMusic.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _rxSong.FontWeight = FontWeights.SemiBold;
        Cell(rxMusic, rxCoverBox, 0);
        Cell(rxMusic, Stack(_rxState, _rxSong, _rxArtist, _rxAlbum), 1);

        var rxPlayActions = Columns(1.2, 1);
        _rxPlayPauseBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        _rxDisconnectBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        _rxPlayPauseBtn.IsEnabled = false;
        _rxDisconnectBtn.IsEnabled = false;
        Cell(rxPlayActions, _rxPlayPauseBtn, 0);
        Cell(rxPlayActions, _rxDisconnectBtn, 1);

        _rxHardwareOffset.HorizontalAlignment = HorizontalAlignment.Stretch;
        Cell(_rxPlaybackPanel, Card(Stack(rxMusic, rxPlayActions, _rxHardwareOffset)), 0);

        // Right column: 同步指标 + 主机控制
        var rxTelemetry = Columns(1, 1);
        Cell(rxTelemetry, Stack(Label("延迟目标", 12), _rxTargetText, Label("输出缓冲", 12), _rxBufferText), 0);
        Cell(rxTelemetry, Stack(Label("校时 RTT", 12), _rxRttText, Label("对齐偏差", 12), _rxErrorText), 1);
        var rxMetricsCard = Card(Stack(SectionTitle("同步指标"), rxTelemetry, _rxSyncDetail));

        var rxProgressRow = new Grid { ColumnSpacing = 10 };
        rxProgressRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rxProgressRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        rxProgressRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        AutomationProperties.SetName(_rxProgressSlider, "播放进度");
        Cell(rxProgressRow, _rxPositionText, 0);
        Cell(rxProgressRow, _rxProgressSlider, 1);
        Cell(rxProgressRow, _rxDurationText, 2);

        var rxTransport = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        _rxPrevBtn.IsEnabled = _rxHostPlayBtn.IsEnabled = _rxNextBtn.IsEnabled = _rxMuteBtn.IsEnabled = false;
        rxTransport.Children.Add(_rxPrevBtn);
        rxTransport.Children.Add(_rxHostPlayBtn);
        rxTransport.Children.Add(_rxNextBtn);
        rxTransport.Children.Add(_rxMuteBtn);

        _rxVolumeSlider.VerticalAlignment = VerticalAlignment.Center;
        var rxVolRow = RowSplit(_rxVolumeSlider, _rxVolumeText, 10);
        var rxRemoteCard = Card(Stack(SectionTitle("主机控制"), rxProgressRow, rxTransport, rxVolRow, _rxRemoteFeedback));

        var rxRightCol = new StackPanel { Spacing = 16 };
        rxRightCol.Children.Add(rxMetricsCard);
        rxRightCol.Children.Add(rxRemoteCard);
        Cell(_rxPlaybackPanel, rxRightCol, 1);

        _rxPageContent.Children.Add(_rxPlaybackPanel);

        var outer = new StackPanel { Spacing = 12, Padding = new Thickness(0, 0, 8, 8) };
        outer.Children.Add(_rxLockNotice);
        outer.Children.Add(_rxPageContent);

        _receiveScroll = new ScrollViewer
        {
            Content = outer,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Visibility = Visibility.Collapsed
        };
        Grid.SetRow(_receiveScroll, 0);
        _pageHost.Children.Add(_receiveScroll);
    }

    void BuildAboutPage()
    {
        var appTitle = Label("宿舍之音 · DormCast", 22);
        appTitle.FontWeight = FontWeights.SemiBold;
        var headerCard = Card(Stack(appTitle, Label($"版本 v{CurrentVersion}", 14)));

        var linksRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 16 };
        linksRow.Children.Add(WebLink("GitHub 仓库", "https://github.com/DrivingGodJ/DormCast"));
        linksRow.Children.Add(WebLink("全部发行版", "https://github.com/DrivingGodJ/DormCast/releases/latest"));
        var linksCard = Card(Stack(SectionTitle("项目链接"), linksRow));

        _aboutInstallUpdateBtn.Visibility = Visibility.Collapsed;
        var updateButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        updateButtons.Children.Add(_update);
        updateButtons.Children.Add(_aboutInstallUpdateBtn);
        var updateCard = Card(Stack(SectionTitle("软件更新"), _aboutUpdateStatus, updateButtons));

        var aboutContent = new StackPanel { Spacing = 16, Padding = new Thickness(0, 0, 8, 8) };
        aboutContent.Children.Add(headerCard);
        aboutContent.Children.Add(linksCard);
        aboutContent.Children.Add(updateCard);
        aboutContent.Children.Add(_exitBtn);

        _aboutScroll = new ScrollViewer
        {
            Content = aboutContent,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Visibility = Visibility.Collapsed
        };
        Grid.SetRow(_aboutScroll, 0);
        _pageHost.Children.Add(_aboutScroll);
    }
}

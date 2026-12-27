using QRCoder;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    enum JoinDisplayMode { Fixed, Ipv4, Tailnet }

    // Active server addresses stay live simultaneously; this selection controls only presentation.
    JoinDisplayMode _joinDisplayMode = JoinDisplayMode.Fixed;
    bool _syncingJoinMode;
    string? DisplayedJoinUrl => _joinDisplayMode switch
    {
        JoinDisplayMode.Fixed => _host.JoinUrl,
        JoinDisplayMode.Ipv4 => _host.IpJoinUrl,
        JoinDisplayMode.Tailnet => _host.TailnetJoinUrl,
        _ => _host.JoinUrl
    };

    void SetJoinModeSelection(JoinDisplayMode mode)
    {
        _syncingJoinMode = true;
        try { _joinMode.SelectedIndex = (int)mode; }
        finally { _syncingJoinMode = false; }
    }

    void SyncJoinModeAvailability()
    {
        if (!_host.Running || _busy || _receiver != null)
        {
            _joinMode.IsEnabled = false;
            _joinModeMdns.IsEnabled = false;
            _joinModeIpv4.IsEnabled = false;
            _joinModeTailnet.IsEnabled = false;
            return;
        }

        var fixedOk = _host.FixedAddressAvailable;
        var tailnetOk = _host.TailnetActive;
        _joinMode.IsEnabled = true;
        _joinModeIpv4.IsEnabled = true;
        if (fixedOk) _joinModeMdns.IsEnabled = true;
        if (tailnetOk) _joinModeTailnet.IsEnabled = true;

        if (_joinDisplayMode == JoinDisplayMode.Fixed && !fixedOk)
        {
            _joinDisplayMode = JoinDisplayMode.Ipv4;
            SetJoinModeSelection(_joinDisplayMode);
            _detail.Text = "固定地址不可用，已自动切换 IPv4";
            _ = RefreshJoinSafeAsync();
        }
        else if (_joinDisplayMode == JoinDisplayMode.Tailnet && !tailnetOk)
        {
            _joinDisplayMode = fixedOk ? JoinDisplayMode.Fixed : JoinDisplayMode.Ipv4;
            SetJoinModeSelection(_joinDisplayMode);
            _ = RefreshJoinSafeAsync();
        }

        _joinModeMdns.IsEnabled = fixedOk;
        _joinModeTailnet.IsEnabled = tailnetOk;
    }

    async Task RefreshJoinAsync()
    {
        var url = DisplayedJoinUrl;
        _joinTitle.Text = _joinDisplayMode == JoinDisplayMode.Tailnet
            ? "Tailnet · 浏览器或客户端扫码加入" : "扫码加入";
        _url.Text = url ?? "";
        _qr.Source = null;
        if (url == null) return;
        using var code = QRCodeGenerator.GenerateQrCode(url, QRCodeGenerator.ECCLevel.M);
        using var png = new PngByteQRCode(code);
        var image = await DecodeAsync(png.GetGraphic(6), 368);
        // A stop or another selection can complete while image decoding yields to the UI.
        if (_host.Running && DisplayedJoinUrl == url) _qr.Source = image;
    }

    async Task RefreshJoinSafeAsync()
    {
        try { await RefreshJoinAsync(); }
        catch (Exception ex) { _detail.Text = "二维码更新失败"; DormCast.Hosting.AppLog.Write("Join QR update", ex); }
    }

    async Task SwitchJoinModeAsync(JoinDisplayMode mode)
    {
        if (mode == JoinDisplayMode.Fixed && !_host.FixedAddressAvailable)
        {
            if (_joinDisplayMode == JoinDisplayMode.Fixed) _joinDisplayMode = JoinDisplayMode.Ipv4;
            SetJoinModeSelection(_joinDisplayMode);
            return;
        }
        if (mode == JoinDisplayMode.Tailnet && !_host.TailnetActive)
        {
            if (_joinDisplayMode == JoinDisplayMode.Tailnet)
                _joinDisplayMode = _host.FixedAddressAvailable ? JoinDisplayMode.Fixed : JoinDisplayMode.Ipv4;
            SetJoinModeSelection(_joinDisplayMode);
            return;
        }
        // SelectionChanged can precede SelectedIndex updating. Use its AddedItems value.
        _joinDisplayMode = mode;
        if (!_host.Running || _busy) return;
        await RefreshJoinSafeAsync();
    }
}

using QRCoder;

namespace DormCast.Desktop;

public sealed partial class MainWindow
{
    // Both server addresses stay active; this selection controls only presentation.
    bool _useIpv4Join;
    bool _syncingJoinMode;
    string? DisplayedJoinUrl => _useIpv4Join ? _host.IpJoinUrl : _host.JoinUrl;

    void SetJoinModeSelection(bool useIpv4)
    {
        _syncingJoinMode = true;
        try { _joinMode.SelectedIndex = useIpv4 ? 1 : 0; }
        finally { _syncingJoinMode = false; }
    }

    void SyncJoinModeAvailability()
    {
        if (!_host.Running || _busy || _receiver != null)
        {
            _joinMode.IsEnabled = false;
            _joinModeMdns.IsEnabled = false;
            _joinModeIpv4.IsEnabled = false;
            return;
        }

        var fixedOk = _host.FixedAddressAvailable;
        _joinMode.IsEnabled = true;
        _joinModeIpv4.IsEnabled = true;
        if (!fixedOk && !_useIpv4Join)
        {
            _useIpv4Join = true;
            SetJoinModeSelection(useIpv4: true);
            _detail.Text = "固定地址不可用，已自动切换 IPv4";
            _ = RefreshJoinSafeAsync();
        }
        _joinModeMdns.IsEnabled = fixedOk;
    }

    async Task RefreshJoinAsync()
    {
        var url = DisplayedJoinUrl;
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

    async Task SwitchJoinModeAsync(bool useIpv4)
    {
        if (!useIpv4 && !_host.FixedAddressAvailable)
        {
            _useIpv4Join = true;
            SetJoinModeSelection(useIpv4: true);
            return;
        }
        // SelectionChanged can precede SelectedIndex updating. Use its AddedItems value.
        _useIpv4Join = useIpv4;
        if (!_host.Running || _busy) return;
        await RefreshJoinSafeAsync();
    }
}

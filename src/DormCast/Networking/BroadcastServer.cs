using System.Collections.Concurrent;
using System.Net;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Reflection;
using System.Text;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Synchronization;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Logging;

[assembly: InternalsVisibleTo("DormCast.Checks")]

namespace DormCast.Networking;

public sealed class BroadcastServer(BroadcastOptions options, LanInterface nic, AudioEngine audio, IHostController? controller = null, TailnetInterface? tailnet = null) : IAsyncDisposable
{
    internal enum ListenerAccess
    {
        Denied,
        Lan,
        Tailnet
    }

    readonly TailnetInterface? _tailnet = ValidateTailnet(tailnet, options.TailnetEnabled);
    readonly JoinIdentity _identity = JoinIdentity.Persistent;
    readonly byte[] _token = Convert.FromHexString(JoinIdentity.Persistent.Token);
    readonly byte[]? _tailnetToken = tailnet == null ? null : Convert.FromHexString(JoinIdentity.Persistent.TailnetToken!);
    readonly StableAddressPublisher _address = new();
    readonly IHostController _control = controller ?? new HostControlService(options);
    readonly bool _ownsController = controller == null;
    readonly ConcurrentDictionary<string, IClientSession> _clients = new();
    readonly ConcurrentDictionary<string, Task> _tasks = new();
    readonly SemaphoreSlim _slots = new(16);
    readonly CancellationTokenSource _stop = new();
    WebApplication? _app;
    public BroadcastOptions Options => options;
    public SyncCoordinator Synchronization { get; } = new();
    public LanInterface Interface => nic;
    public TailnetInterface? Tailnet => _tailnet;
    public bool TailnetActive => _tailnet != null;
    public double NowMs => audio.NowMs;
    public object AudioSnapshot => audio.Snapshot();
    public int ConnectedCount => _clients.Values.Count(c => c.Connected);
    public object[] Clients => _clients.Values.Select(c => c.Snapshot()).ToArray();
    public NowPlayingInfo NowPlaying => _control.NowPlaying;
    public HostControlState HostControl => _control.ControlState;
    public string AddressStatus => _address.Status;
    public bool FixedAddressAvailable => _address.IsAvailable;
    // Discovery never carries a reusable join key. This capability is only valid
    // for artwork, on this listener, for the lifetime of this broadcast.
    readonly byte[] _artworkKey = RandomNumberGenerator.GetBytes(32);
    internal string CoverToken(bool isTailnet) => isTailnet ? Convert.ToHexStringLower(_artworkKey) : _identity.Token;
    internal bool AnnounceTailnet { get; init; } = true;
    Task? _publisher;
    public string BaseUrl => $"http://{nic.Address}:{options.Port}";
    public string JoinUrl => $"http://{_identity.HostName}:{options.Port}/#join={_identity.Token}";
    public string IpJoinUrl => $"{BaseUrl}/#join={_identity.Token}";
    public string? TailnetBaseUrl => _tailnet == null ? null : $"http://{_tailnet.Address}:{options.Port}";
    public string? TailnetJoinUrl => _tailnet == null ? null : $"{TailnetBaseUrl}/";

    static TailnetInterface? ValidateTailnet(TailnetInterface? value, bool enabled)
    {
        if (enabled != (value != null))
            throw new ArgumentException("请同时启用 Tailnet 并选择可用的 Tailscale 地址。");
        if (value == null) return null;
        if (!TailnetInterface.IsTailnet(value.Address))
            throw new ArgumentException("Tailnet 地址必须位于 100.64.0.0/10 范围内。");
        var normalized = NormalizeIp(value.Address)!;
        return ReferenceEquals(normalized, value.Address) ? value : value with { Address = normalized };
    }

    internal static IPAddress? NormalizeIp(IPAddress? ip) =>
        ip?.IsIPv4MappedToIPv6 == true ? ip.MapToIPv4() : ip;

    internal static ListenerAccess EvaluateRequestPolicy(
        IPAddress? localIp,
        IPAddress? remoteIp,
        string? host,
        int? hostPort,
        string? path,
        LanInterface lan,
        string lanHostName,
        int listenPort,
        TailnetInterface? tailnet)
    {
        var local = NormalizeIp(localIp);
        var remote = NormalizeIp(remoteIp);
        if (local == null || remote == null || string.IsNullOrEmpty(host) || hostPort != listenPort)
            return ListenerAccess.Denied;

        var lanIp = NormalizeIp(lan.Address)!;
        if (local.Equals(lanIp))
        {
            if (!lan.Contains(remote)) return ListenerAccess.Denied;
            var validLanHost = host.Equals(lanIp.ToString(), StringComparison.Ordinal)
                || host.Equals(lanHostName, StringComparison.OrdinalIgnoreCase);
            return validLanHost ? ListenerAccess.Lan : ListenerAccess.Denied;
        }

        if (tailnet != null)
        {
            var tailnetIp = NormalizeIp(tailnet.Address)!;
            if (local.Equals(tailnetIp))
            {
                if (!TailnetInterface.IsTailnet(remote)) return ListenerAccess.Denied;
                if (!host.Equals(tailnetIp.ToString(), StringComparison.Ordinal)) return ListenerAccess.Denied;
                return path is "/signal" or "/stream" || Asset(path).file != "" || path?.StartsWith("/cover/", StringComparison.Ordinal) == true
                    ? ListenerAccess.Tailnet : ListenerAccess.Denied;
            }
        }

        return ListenerAccess.Denied;
    }

    public Task<HostControlResult> ControlAsync(string action, float? level, float? delta, bool? muted, double? position = null, CancellationToken ct = default) =>
        _control.ExecuteAsync(action, level, delta, muted, position, ct);
    public void NotifyHostStateChanged(string? excludeSessionId = null)
    {
        foreach (var client in _clients.Values)
            if (client.Id != excludeSessionId) client.PushHostState();
    }
    public bool Authenticate(string? value, bool isTailnet = false)
    {
        return Matches(value, isTailnet ? _tailnetToken : _token);
    }
    static bool Matches(string? value, byte[]? expected)
    {
        if (expected == null || value?.Length != 64) return false;
        try { return CryptographicOperations.FixedTimeEquals(Convert.FromHexString(value), expected); } catch (FormatException) { return false; }
    }
    public async Task StartAsync()
    {
        options.Validate();
        if (_tailnet != null && !_tailnet.IsAvailable())
            throw new IOException("Tailscale 地址已失效，请刷新网卡后再试。");
        var builder = WebApplication.CreateSlimBuilder(new WebApplicationOptions { Args = [], ContentRootPath = AppContext.BaseDirectory });
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(k =>
        {
            k.Listen(nic.Address, options.Port);
            if (_tailnet != null) k.Listen(_tailnet.Address, options.Port);
            k.Limits.MaxRequestBodySize = 32768;
            k.Limits.MaxConcurrentConnections = 48;
            k.Limits.RequestHeadersTimeout = TimeSpan.FromSeconds(8);
        });
        _app = builder.Build();
        _app.UseWebSockets(new WebSocketOptions { KeepAliveInterval = TimeSpan.FromSeconds(15), KeepAliveTimeout = TimeSpan.FromSeconds(45) });
        _app.Run(HandleAsync);
        await _app.StartAsync(_stop.Token).ConfigureAwait(false);
        await _address.StartAndVerifyAsync(nic, _identity, options.Port, options.Name, _stop.Token).ConfigureAwait(false);
        if (_tailnet != null && AnnounceTailnet)
            _publisher = Task.Run(() => TailnetDiscovery.PublishAsync(_tailnet, _identity.HostName, options.Port, options.Name, _stop.Token));
        _control.StateChanged += OnHostStateChanged;
        _control.Start();
        audio.FrameReady += FanOut;
    }
    void OnHostStateChanged() => NotifyHostStateChanged();
    void FanOut(EncodedFrame frame) { foreach (var client in _clients.Values) client.Enqueue(frame); }
    async Task HandleAsync(HttpContext context)
    {
        var access = EvaluateRequestPolicy(
            context.Connection.LocalIpAddress,
            context.Connection.RemoteIpAddress,
            context.Request.Host.Host,
            context.Request.Host.Port,
            context.Request.Path.Value,
            nic,
            _identity.HostName,
            options.Port,
            _tailnet);
        var isTailnet = access == ListenerAccess.Tailnet;
        if (access == ListenerAccess.Denied || (isTailnet && context.Request.Host.Value != $"{_tailnet!.Address}:{options.Port}"))
        { context.Response.StatusCode = 403; return; }
        context.Response.Headers["Cache-Control"] = "no-store";
        context.Response.Headers["X-Content-Type-Options"] = "nosniff";
        context.Response.Headers["Referrer-Policy"] = "no-referrer";
        context.Response.Headers["Content-Security-Policy"] = $"default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self' ws://{context.Request.Host}; media-src 'self' blob:; img-src 'self' data: blob:; frame-ancestors 'none'; base-uri 'none'";
        if (context.Request.Path == "/signal" && context.WebSockets.IsWebSocketRequest)
        {
            if (_stop.IsCancellationRequested) { context.Response.StatusCode = 503; return; }
            if (context.Request.Headers.Origin != $"http://{context.Request.Host}") { context.Response.StatusCode = 403; return; }
            if (!await _slots.WaitAsync(0).ConfigureAwait(false)) { context.Response.StatusCode = 429; return; }
            try
            {
                var socket = await context.WebSockets.AcceptWebSocketAsync().ConfigureAwait(false);
                var session = new ClientSession(socket, this, context.Connection.RemoteIpAddress!, isTailnet);
                _clients[session.Id] = session;
                var task = session.RunAsync(_stop.Token); _tasks[session.Id] = task;
                try { await task.ConfigureAwait(false); }
                finally { _clients.TryRemove(session.Id, out _); _tasks.TryRemove(session.Id, out _); Synchronization.Remove(session.Id); }
            }
            finally { _slots.Release(); }
            return;
        }
        if (context.Request.Path == "/stream" && context.WebSockets.IsWebSocketRequest)
        {
            if (_stop.IsCancellationRequested) { context.Response.StatusCode = 503; return; }
            var origin = context.Request.Headers.Origin.ToString();
            if (!string.IsNullOrEmpty(origin) && origin != $"http://{context.Request.Host}") { context.Response.StatusCode = 403; return; }
            if (!await _slots.WaitAsync(0).ConfigureAwait(false)) { context.Response.StatusCode = 429; return; }
            try
            {
                var socket = await context.WebSockets.AcceptWebSocketAsync().ConfigureAwait(false);
                var session = new TimelineSession(socket, this, isTailnet);
                _clients[session.Id] = session;
                var task = session.RunAsync(_stop.Token); _tasks[session.Id] = task;
                try { await task.ConfigureAwait(false); }
                finally { _clients.TryRemove(session.Id, out _); _tasks.TryRemove(session.Id, out _); Synchronization.Remove(session.Id); }
            }
            finally { _slots.Release(); }
            return;
        }
        if (context.Request.Method != "GET") { context.Response.StatusCode = 405; return; }
        if (context.Request.Path.StartsWithSegments("/cover", out var coverPath))
        {
            var authorization = context.Request.Headers.Authorization.ToString();
            if (!authorization.StartsWith("Bearer ", StringComparison.Ordinal) || !(Authenticate(authorization[7..], isTailnet) || (isTailnet && Matches(authorization[7..], _artworkKey)))) { context.Response.StatusCode = 401; return; }
            var cover = _control.Cover(coverPath.Value?.Trim('/') ?? "");
            if (cover == null) { context.Response.StatusCode = 404; return; }
            context.Response.ContentType = cover.ContentType; await context.Response.Body.WriteAsync(cover.Bytes, context.RequestAborted).ConfigureAwait(false); return;
        }
        if (context.Request.Path == "/stream" || context.Request.Path == "/signal") { context.Response.StatusCode = 400; return; }
        var (file, mime) = Asset(context.Request.Path.Value);
        if (file == "") { context.Response.StatusCode = 404; return; }
        await using var resource = Assembly.GetExecutingAssembly().GetManifestResourceStream($"DormCast.wwwroot.{file}")!;
        context.Response.ContentType = mime;
        await resource.CopyToAsync(context.Response.Body, context.RequestAborted).ConfigureAwait(false);
    }
    static (string file, string mime) Asset(string? path) => path switch
    {
        "/" or "/index.html" => ("index.html", "text/html; charset=utf-8"),
        "/app.js" => ("app.js", "text/javascript; charset=utf-8"),
        "/sync.js" => ("sync.js", "text/javascript; charset=utf-8"),
        "/theme.js" => ("theme.js", "text/javascript; charset=utf-8"),
        "/media.js" => ("media.js", "text/javascript; charset=utf-8"),
        "/style.css" => ("style.css", "text/css; charset=utf-8"),
        "/apple-touch-icon.png" => ("apple-touch-icon.png", "image/png"),
        "/favicon.png" => ("favicon.png", "image/png"),
        "/icon-192.png" => ("icon-192.png", "image/png"),
        "/icon-512.png" => ("icon-512.png", "image/png"),
        "/manifest.webmanifest" => ("manifest.webmanifest", "application/manifest+json"),
        _ => ("", "")
    };

    public async ValueTask DisposeAsync()
    {
        audio.FrameReady -= FanOut;
        _control.StateChanged -= OnHostStateChanged;
        if (_ownsController) await _control.DisposeAsync().ConfigureAwait(false);
        _address.Dispose();
        await Task.WhenAll(_clients.Values.Select(c => c.EndAsync())).ConfigureAwait(false);
        // Give the serialized writers one bounded interval to deliver the end notice.
        var remaining = Task.WhenAll(_tasks.Values);
        if (await Task.WhenAny(remaining, Task.Delay(800)).ConfigureAwait(false) != remaining) _stop.Cancel();
        _stop.Cancel();
        if (_publisher != null) await _publisher.ConfigureAwait(false);
        try { await remaining.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); } catch (Exception ex) { AppLog.Write("Session cleanup", ex); }
        if (_app != null)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            try { await _app.StopAsync(timeout.Token).ConfigureAwait(false); }
            finally { await _app.DisposeAsync().ConfigureAwait(false); }
        }
        _stop.Dispose(); _slots.Dispose();
    }
}

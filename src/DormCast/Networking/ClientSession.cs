using System.Net.WebSockets;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Synchronization;
using DormCast.Transport;

namespace DormCast.Networking;

public sealed class ClientSession(WebSocket socket, BroadcastServer server, IPAddress signalAddress, bool isTailnet = false) : IClientSession
{
    sealed record ClockPong(double ClientMs, double ReceivedMs);
    readonly Channel<object> _outgoing = Channel.CreateBounded<object>(new BoundedChannelOptions(32)
    { FullMode = BoundedChannelFullMode.Wait, SingleReader = true, SingleWriter = false });
    readonly CancellationTokenSource _stop = new();
    ListenerPeer? _peer;
    JsonElement? _metrics;
    bool _background;
    volatile bool _authenticated;
    volatile bool _compensationReady;
    double? _baseLatency;
    double? _metricsAt, _measuredAt;
    public string Id { get; } = Guid.NewGuid().ToString("N")[..8];
    public string Name { get; private set; } = "浏览器";
    bool LocalPreview => server.Options.HostPlayback && signalAddress.Equals(isTailnet ? server.Tailnet?.Address : server.Interface.Address);
    public bool Connected => _peer?.Connected == true && !LocalPreview;
    public object Snapshot() => new { id = Id, name = Name, transport = isTailnet ? "tailnet" : "lan", state = LocalPreview ? "主机网页预览" : _peer?.State ?? "authenticating", localPreview = LocalPreview, background = _background, sendDelayMs = _peer?.SendDelayMs ?? 0, plannedSendDelayMs = _peer?.PlannedSendDelayMs ?? 0, baselineMs = _baseLatency, metricsAgeMs = _metricsAt is { } m ? (double?)Math.Max(0, server.NowMs - m) : null, measurementAgeMs = _measuredAt is { } t ? (double?)Math.Max(0, server.NowMs - t) : null, metrics = _metrics, sentFrames = _peer?.SentFrames ?? 0, droppedFrames = _peer?.DroppedFrames ?? 0 };
    void Send(object value) { if (!_outgoing.Writer.TryWrite(value)) { try { _stop.Cancel(); } catch (ObjectDisposedException) { } } }
    public void PushHostState()
    {
        if (!_authenticated) return;
        _outgoing.Writer.TryWrite(new { type = "host-state", nowPlaying = server.NowPlaying, hostControl = server.HostControl });
    }
    public void Enqueue(EncodedFrame frame) => _peer?.Enqueue(frame);
    public Task EndAsync()
    {
        Send(new { type = "ended", message = "主机已停止广播" });
        _outgoing.Writer.TryComplete();
        return Task.CompletedTask;
    }
    public async Task RunAsync(CancellationToken serverStop)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(serverStop, _stop.Token);
        var ct = linked.Token;
        Task? writer = null, heartbeat = null;
        try
        {
            using var authTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
            authTimeout.CancelAfter(TimeSpan.FromSeconds(5));
            var hello = await ReadAsync(authTimeout.Token).ConfigureAwait(false);
            var token = hello.TryGetProperty("token", out var field) && field.ValueKind == JsonValueKind.String ? field.GetString() : null;
            if (hello.GetProperty("type").GetString() != "hello" || !((isTailnet && token == "") || server.Authenticate(token, isTailnet)))
            {
                await socket.CloseAsync(WebSocketCloseStatus.PolicyViolation, "加入链接无效，请重新扫码", authTimeout.Token).ConfigureAwait(false);
                return;
            }
            Name = hello.TryGetProperty("name", out var name) ? new string((name.GetString() ?? "浏览器").Where(c => !char.IsControl(c)).Take(80).ToArray()) : "浏览器";
            var initialSync = server.Synchronization.GetState(server.NowMs);
            var initialHoldMs = server.Options.SyncEnabled ? Math.Clamp(initialSync.PlayoutTargetMs - 110, 0, 1800) : 0;
            Send(new { type = "welcome", id = Id, coverToken = server.CoverToken(isTailnet), name = server.Options.Name, bufferMs = server.Options.BufferMs, frameMs = server.Options.FrameMs, bitrate = AudioEngine.BitrateBps, sampleRate = 48000, serverMs = server.NowMs, syncEnabled = server.Options.SyncEnabled, serverCompensation = true, syncTargetMs = initialSync.TargetMs, timelineStartMs = AudioEngine.TimelineStartMs, localMonitorOnly = LocalPreview, nowPlaying = server.NowPlaying, hostControl = server.HostControl });
            _authenticated = true;
            writer = WriteLoopAsync(ct);
            _peer = new ListenerPeer(server.Interface, signalAddress, server.Options.FrameMs, initialHoldMs, isTailnet ? server.Tailnet!.Address : null) { Signal = Send };
            heartbeat = HeartbeatAsync(ct);
            using var negotiate = CancellationTokenSource.CreateLinkedTokenSource(ct);
            negotiate.CancelAfter(TimeSpan.FromSeconds(12));
            var earlyCandidates = new List<JsonElement>();
            var offer = await ReadAsync(negotiate.Token).ConfigureAwait(false);
            while (offer.GetProperty("type").GetString() is "candidate" or "control" or "ping" or "visibility")
            {
                var earlyType = offer.GetProperty("type").GetString();
                if (earlyType == "candidate") { if (earlyCandidates.Count < 32) earlyCandidates.Add(offer.Clone()); }
                else if (earlyType == "control") await HandleControlAsync(offer, negotiate.Token).ConfigureAwait(false);
                else if (earlyType == "ping")
                {
                    var clientMs = offer.GetProperty("clientMs").GetDouble();
                    if (!double.IsFinite(clientMs)) throw new ArgumentException("Invalid clock probe");
                    Send(new ClockPong(clientMs, server.NowMs));
                }
                else if (earlyType == "visibility")
                {
                    _background = offer.GetProperty("hidden").GetBoolean();
                    server.Synchronization.SetBackground(Id, _background);
                }
                offer = await ReadAsync(negotiate.Token).ConfigureAwait(false);
            }
            if (offer.GetProperty("type").GetString() != "offer") throw new ArgumentException("Expected audio offer");
            await _peer.AnswerAsync(offer.GetProperty("sdp").GetString() ?? "").ConfigureAwait(false);
            foreach (var early in earlyCandidates) Candidate(early);
            while (!ct.IsCancellationRequested && socket.State == WebSocketState.Open)
            {
                // Protocol ping/pong remains alive when mobile browsers throttle JavaScript timers.
                var message = await ReadAsync(ct).ConfigureAwait(false);
                switch (message.GetProperty("type").GetString())
                {
                    case "candidate":
                        Candidate(message);
                        break;
                    case "ping":
                        var clientMs = message.GetProperty("clientMs").GetDouble();
                        if (!double.IsFinite(clientMs)) throw new ArgumentException("Invalid clock probe");
                        Send(new ClockPong(clientMs, server.NowMs));
                        break;
                    case "metrics":
                        _metrics = message.GetProperty("data").Clone(); _metricsAt = server.NowMs; break;
                    case "visibility":
                        _background = message.GetProperty("hidden").GetBoolean();
                        server.Synchronization.SetBackground(Id, _background); break;
                    case "control":
                        await HandleControlAsync(message, ct).ConfigureAwait(false);
                        break;
                    case "sync-report":
                        if (server.Options.SyncEnabled)
                        {
                            var report = message.GetProperty("data");
                            var playing = report.GetProperty("playing").GetBoolean();
                            var natural = report.TryGetProperty("naturalMs", out var n) && n.ValueKind == JsonValueKind.Number ? n.GetDouble() : double.NaN;
                            var uncertainty = report.TryGetProperty("uncertaintyMs", out var u) && u.ValueKind == JsonValueKind.Number ? u.GetDouble() : double.NaN;
                            // Source-clock latency already contains our sender hold. Remove it before choosing the slowest base path.
                            var baseline = natural - (_peer?.SendDelayMs ?? 0);
                            SyncState? sync = null;
                            if (server.Synchronization.Report(Id, $"{Name} · {Id[..4]}", Math.Max(0, baseline), uncertainty, playing && !LocalPreview, server.NowMs))
                            {
                                _baseLatency = server.Synchronization.Baseline(Id); _measuredAt = server.NowMs;
                                if (server.Synchronization.Samples(Id) >= 3 && _baseLatency is { } stableBase)
                                {
                                    sync = server.Synchronization.GetState(server.NowMs);
                                    _peer?.SetCompensation(sync.PlayoutTargetMs - stableBase);
                                }
                            }
                            else if (!playing)
                            {
                                _compensationReady = false;
                            }
                            server.Synchronization.SetBackground(Id, _background);
                            if (playing && !_compensationReady) _compensationReady = SendTimeline(sync);
                        }
                        break;
                    default: throw new ArgumentException("Unknown signalling message");
                }
            }
        }
        catch (Exception ex) when (ex is OperationCanceledException or WebSocketException or IOException) { }
        catch (Exception ex) { AppLog.Write("Client session rejected/failed", ex); }
        finally
        {
            linked.Cancel(); _outgoing.Writer.TryComplete();
            if (heartbeat != null) try { await heartbeat.ConfigureAwait(false); } catch (OperationCanceledException) { }
            if (writer != null) try { await writer.ConfigureAwait(false); } catch (Exception ex) when (ex is OperationCanceledException or WebSocketException) { }
            if (_peer != null) await _peer.DisposeAsync().ConfigureAwait(false);
            socket.Abort(); socket.Dispose(); _stop.Dispose();
        }
    }
    async Task HandleControlAsync(JsonElement message, CancellationToken ct)
    {
        var action = message.TryGetProperty("action", out var a) && a.ValueKind == JsonValueKind.String ? a.GetString() ?? "" : "";
        float? level = message.TryGetProperty("level", out var l) && l.ValueKind == JsonValueKind.Number && l.TryGetSingle(out var lf) ? lf : null;
        float? delta = message.TryGetProperty("delta", out var d) && d.ValueKind == JsonValueKind.Number && d.TryGetSingle(out var df) ? df : null;
        bool? muted = message.TryGetProperty("muted", out var m) && (m.ValueKind == JsonValueKind.True || m.ValueKind == JsonValueKind.False) ? m.GetBoolean() : null;
        double? position = message.TryGetProperty("position", out var p) && p.ValueKind == JsonValueKind.Number && p.TryGetDouble(out var pd) ? pd
            : message.TryGetProperty("positionSeconds", out var ps) && ps.ValueKind == JsonValueKind.Number && ps.TryGetDouble(out var psd) ? psd
            : null;
        var result = await server.ControlAsync(action, level, delta, muted, position, ct).ConfigureAwait(false);
        Send(new { type = "control-result", ok = result.Ok, action = result.Action, message = result.Message, hostControl = result.State ?? server.HostControl, nowPlaying = result.NowPlaying ?? server.NowPlaying });
        if (result.Ok) server.NotifyHostStateChanged(Id);
    }
    void Candidate(JsonElement message)
    {
        var c = message.GetProperty("candidate");
        _peer!.AddCandidate(c.GetProperty("candidate").GetString() ?? "", c.TryGetProperty("sdpMid", out var mid) ? mid.GetString() : null,
            c.TryGetProperty("sdpMLineIndex", out var index) && index.ValueKind == JsonValueKind.Number ? index.GetUInt16() : (ushort)0);
    }
    async Task<JsonElement> ReadAsync(CancellationToken ct)
    {
        var bytes = new byte[32768]; var size = 0;
        while (true)
        {
            if (size == bytes.Length) throw new ArgumentException("Signal exceeds 32KiB");
            var read = await socket.ReceiveAsync(bytes.AsMemory(size), ct).ConfigureAwait(false);
            if (read.MessageType == WebSocketMessageType.Close) throw new IOException("WebSocket closed");
            if (read.MessageType != WebSocketMessageType.Text) throw new ArgumentException("Text messages only");
            size += read.Count;
            if (read.EndOfMessage) { using var doc = JsonDocument.Parse(bytes.AsMemory(0, size), new JsonDocumentOptions { MaxDepth = 12 }); return doc.RootElement.Clone(); }
        }
    }
    async Task WriteLoopAsync(CancellationToken ct)
    {
        try
        {
            await foreach (var value in _outgoing.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct); deadline.CancelAfter(3000);
                var wire = value is ClockPong pong ? new { type = "pong", clientMs = pong.ClientMs, serverReceiveMs = pong.ReceivedMs, serverSendMs = server.NowMs } : value;
                await socket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(wire), WebSocketMessageType.Text, true, deadline.Token).ConfigureAwait(false);
            }
            using var closeTimeout = new CancellationTokenSource(500);
            if (socket.State == WebSocketState.Open) await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "broadcast ended", closeTimeout.Token).ConfigureAwait(false);
        }
        finally { _stop.Cancel(); }
    }
    bool SendTimeline(SyncState? precomputed = null)
    {
        var sync = precomputed ?? server.Synchronization.GetState(server.NowMs);
        var senderMs = _peer?.SendDelayMs ?? 0;
        var plannedMs = _peer?.PlannedSendDelayMs ?? 0;
        var converged = server.Synchronization.Samples(Id) >= 3 && (_peer == null || Math.Abs(senderMs - plannedMs) <= 12);
        Send(new { type = "timeline", serverMs = server.NowMs, audio = server.AudioSnapshot, nowPlaying = server.NowPlaying, hostControl = server.HostControl,
            compensation = new { senderMs, plannedMs, baselineMs = _baseLatency, background = _background, ready = converged },
            sync = new { enabled = server.Options.SyncEnabled, targetMs = sync.TargetMs, playoutTargetMs = sync.PlayoutTargetMs, desiredMs = sync.DesiredMs, direction = sync.Direction, referenceDevice = sync.ReferenceDevice, measuredDevices = sync.MeasuredDevices, maximumMs = sync.MaximumMs } });
        return converged;
    }
    async Task HeartbeatAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(1000, ct).ConfigureAwait(false);
            var sync = server.Synchronization.GetState(server.NowMs);
            if (server.Options.SyncEnabled && server.Synchronization.Samples(Id) >= 3 && _baseLatency is { } baseline) _peer?.SetCompensation(sync.PlayoutTargetMs - baseline);
            _compensationReady = SendTimeline(sync);
        }
    }
}

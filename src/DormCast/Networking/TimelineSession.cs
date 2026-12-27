using System.Buffers.Binary;
using System.Net.WebSockets;
using System.Text.Json;
using System.Threading.Channels;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Synchronization;

namespace DormCast.Networking;

// Raw WebSocket Opus stream + 48kHz source timestamps for native Desktop / Android receivers.
// Unlike browser WebRTC peers, native clients manage their own jitter/hardware-clock alignment
// directly against the shared timeline target without host-side sender hold.
public sealed class TimelineSession(WebSocket socket, BroadcastServer server, bool isTailnet = false) : IClientSession
{
    sealed record ClockPong(double ClientMs, double ReceivedMs);

    readonly Channel<object> _controlOutgoing = Channel.CreateBounded<object>(new BoundedChannelOptions(64)
    { FullMode = BoundedChannelFullMode.Wait, SingleReader = true, SingleWriter = false });
    readonly Channel<EncodedFrame> _audioOutgoing = Channel.CreateBounded<EncodedFrame>(new BoundedChannelOptions(64)
    { FullMode = BoundedChannelFullMode.DropOldest, SingleReader = true, SingleWriter = false });
    readonly SemaphoreSlim _signal = new(0);
    readonly CancellationTokenSource _stop = new();
    int _signalPending;
    JsonElement? _metrics;
    volatile bool _authenticated;
    double? _baseLatency;
    double? _metricsAt, _measuredAt;
    long _sentFrames, _droppedFrames;

    public string Id { get; } = Guid.NewGuid().ToString("N")[..8];
    public string Name { get; private set; } = "原生客户端";
    public bool Connected => _authenticated && socket.State == WebSocketState.Open;

    public object Snapshot() => new
    {
        id = Id,
        name = Name,
        state = _authenticated ? (isTailnet ? "Tailnet 时间轴" : "原生时间轴") : "authenticating",
        transport = isTailnet ? "tailnet" : "lan",
        localPreview = false,
        background = false,
        sendDelayMs = 0.0,
        plannedSendDelayMs = 0.0,
        baselineMs = _baseLatency,
        metricsAgeMs = _metricsAt is { } m ? (double?)Math.Max(0, server.NowMs - m) : null,
        measurementAgeMs = _measuredAt is { } t ? (double?)Math.Max(0, server.NowMs - t) : null,
        metrics = _metrics,
        sentFrames = Interlocked.Read(ref _sentFrames),
        droppedFrames = Interlocked.Read(ref _droppedFrames)
    };

    void WakeWriter()
    {
        if (Interlocked.Exchange(ref _signalPending, 1) != 0) return;
        try { _signal.Release(); } catch (ObjectDisposedException) { }
    }

    void SendControl(object value)
    {
        if (_controlOutgoing.Writer.TryWrite(value))
        {
            WakeWriter();
            return;
        }
        try { _stop.Cancel(); } catch (ObjectDisposedException) { }
    }

    public void PushHostState()
    {
        if (!_authenticated) return;
        if (_controlOutgoing.Writer.TryWrite(new { type = "host-state", nowPlaying = server.NowPlaying, hostControl = server.HostControl }))
            WakeWriter();
    }

    public void Enqueue(EncodedFrame frame)
    {
        if (!Connected) return;
        // Signal writer via control drop counter if BoundedChannel drops oldest
        if (_audioOutgoing.Writer.TryWrite(frame))
            WakeWriter();
        else
            Interlocked.Increment(ref _droppedFrames);
    }

    public Task EndAsync()
    {
        SendControl(new { type = "ended", message = "主机已停止广播" });
        _controlOutgoing.Writer.TryComplete();
        _audioOutgoing.Writer.TryComplete();
        WakeWriter();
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
            var isHello = hello.TryGetProperty("type", out var typeProp) && typeProp.ValueKind == JsonValueKind.String && typeProp.GetString() == "hello";
            var token = hello.TryGetProperty("token", out var tokProp) && tokProp.ValueKind == JsonValueKind.String ? tokProp.GetString() : null;
            var tokenValid = token == "" || (!isTailnet && token == null) || server.Authenticate(token, isTailnet);
            if (!isHello || !tokenValid)
            {
                await socket.CloseAsync(WebSocketCloseStatus.PolicyViolation, "加入链接无效，请重新扫码", authTimeout.Token).ConfigureAwait(false);
                return;
            }
            Name = hello.TryGetProperty("name", out var name)
                ? new string((name.GetString() ?? "原生客户端").Where(c => !char.IsControl(c)).Take(80).ToArray())
                : "原生客户端";
            // The broadcast may already be sending frames to other listeners. Finish this
            // handshake before exposing the session to audio or host-state fan-out.
            var initialSync = server.Synchronization.GetState(server.NowMs);
            await SendControlMessageAsync(new
            {
                type = "welcome",
                protocol = "timeline-v1",
                id = Id,
                name = server.Options.Name,
                coverToken = server.CoverToken(isTailnet),
                frameMs = server.Options.FrameMs,
                sampleRate = 48000,
                channels = 2,
                bitrate = AudioEngine.BitrateBps,
                serverMs = server.NowMs,
                syncEnabled = server.Options.SyncEnabled,
                syncTargetMs = initialSync.TargetMs,
                playoutTargetMs = initialSync.PlayoutTargetMs,
                timelineStartMs = AudioEngine.TimelineStartMs,
                nowPlaying = server.NowPlaying,
                hostControl = server.HostControl
            }, authTimeout.Token).ConfigureAwait(false);
            _authenticated = true;
            writer = WriteLoopAsync(ct);
            heartbeat = HeartbeatAsync(ct);
            while (!ct.IsCancellationRequested && socket.State == WebSocketState.Open)
            {
                var message = await ReadAsync(ct).ConfigureAwait(false);
                switch (message.GetProperty("type").GetString())
                {
                    case "ping":
                    {
                        var clientMs = message.GetProperty("clientMs").GetDouble();
                        if (!double.IsFinite(clientMs)) throw new ArgumentException("Invalid clock probe");
                        SendControl(new ClockPong(clientMs, server.NowMs));
                        break;
                    }
                    case "sync-report":
                    {
                        var data = message.GetProperty("data");
                        var playing = data.GetProperty("playing").GetBoolean();
                        var natural = data.TryGetProperty("naturalMs", out var n) && n.ValueKind == JsonValueKind.Number ? n.GetDouble() : double.NaN;
                        var uncertainty = data.TryGetProperty("uncertaintyMs", out var u) && u.ValueKind == JsonValueKind.Number ? u.GetDouble() : double.NaN;
                        _metrics = data.Clone();
                        _metricsAt = server.NowMs;
                        if (server.Options.SyncEnabled && server.Synchronization.Report(Id, $"{Name} · {Id[..4]}", Math.Max(0, natural), uncertainty, playing, server.NowMs))
                        {
                            _baseLatency = server.Synchronization.Baseline(Id);
                            _measuredAt = server.NowMs;
                        }
                        break;
                    }
                    case "control":
                        await HandleControlAsync(message, ct).ConfigureAwait(false);
                        break;
                    default:
                        throw new ArgumentException("Unknown timeline signalling message");
                }
            }
        }
        catch (Exception ex) when (ex is OperationCanceledException or WebSocketException or IOException) { }
        catch (Exception ex) { AppLog.Write("Timeline session rejected/failed", ex); }
        finally
        {
            _authenticated = false;
            linked.Cancel();
            _controlOutgoing.Writer.TryComplete();
            _audioOutgoing.Writer.TryComplete();
            if (heartbeat != null) try { await heartbeat.ConfigureAwait(false); } catch (OperationCanceledException) { }
            if (writer != null)
            {
                try { await writer.ConfigureAwait(false); }
                catch (Exception ex) when (ex is OperationCanceledException or WebSocketException or IOException) { }
                catch (Exception ex) { AppLog.Write("Timeline writer failed", ex); }
            }
            socket.Abort();
            socket.Dispose();
            _signal.Dispose();
            _stop.Dispose();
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
        SendControl(new { type = "control-result", ok = result.Ok, action = result.Action, message = result.Message, hostControl = result.State ?? server.HostControl, nowPlaying = result.NowPlaying ?? server.NowPlaying });
        if (result.Ok) server.NotifyHostStateChanged(Id);
    }

    async Task<JsonElement> ReadAsync(CancellationToken ct)
    {
        var bytes = new byte[32768];
        var size = 0;
        while (true)
        {
            if (size == bytes.Length) throw new ArgumentException("Signal exceeds 32KiB");
            var read = await socket.ReceiveAsync(bytes.AsMemory(size), ct).ConfigureAwait(false);
            if (read.MessageType == WebSocketMessageType.Close) throw new IOException("WebSocket closed");
            if (read.MessageType != WebSocketMessageType.Text) throw new ArgumentException("Text messages only");
            size += read.Count;
            if (read.EndOfMessage)
            {
                using var doc = JsonDocument.Parse(bytes.AsMemory(0, size), new JsonDocumentOptions { MaxDepth = 12 });
                return doc.RootElement.Clone();
            }
        }
    }

    async Task SendControlMessageAsync(object value, CancellationToken ct)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(3000);
        var wire = value is ClockPong pong
            ? new { type = "pong", clientMs = pong.ClientMs, serverReceiveMs = pong.ReceivedMs, serverSendMs = server.NowMs }
            : value;
        await socket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(wire), WebSocketMessageType.Text, true, deadline.Token).ConfigureAwait(false);
    }

    async Task SendAudioFrameAsync(EncodedFrame frame, byte[] packetBuffer, CancellationToken ct)
    {
        if (8 + frame.Payload.Length > packetBuffer.Length) return;
        BinaryPrimitives.WriteUInt32LittleEndian(packetBuffer.AsSpan(0, 4), frame.RtpTimestamp);
        BinaryPrimitives.WriteUInt32LittleEndian(packetBuffer.AsSpan(4, 4), frame.Duration);
        frame.Payload.CopyTo(packetBuffer.AsSpan(8));
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(2000);
        await socket.SendAsync(packetBuffer.AsMemory(0, 8 + frame.Payload.Length), WebSocketMessageType.Binary, true, deadline.Token).ConfigureAwait(false);
        Interlocked.Increment(ref _sentFrames);
    }

    async Task WriteLoopAsync(CancellationToken ct)
    {
        var packetBuffer = new byte[2048];
        try
        {
            var ctrlReader = _controlOutgoing.Reader;
            var audioReader = _audioOutgoing.Reader;
            while (!ct.IsCancellationRequested)
            {
                Interlocked.Exchange(ref _signalPending, 0);
                while (ctrlReader.TryRead(out var msg))
                    await SendControlMessageAsync(msg, ct).ConfigureAwait(false);

                while (audioReader.TryRead(out var frame))
                {
                    await SendAudioFrameAsync(frame, packetBuffer, ct).ConfigureAwait(false);
                    while (ctrlReader.TryRead(out var urgentCtrl))
                        await SendControlMessageAsync(urgentCtrl, ct).ConfigureAwait(false);
                }

                if (ctrlReader.Completion.IsCompleted && audioReader.Completion.IsCompleted) break;
                if (Volatile.Read(ref _signalPending) != 0) continue;

                await _signal.WaitAsync(ct).ConfigureAwait(false);
            }

            while (ctrlReader.TryRead(out var tail))
                await SendControlMessageAsync(tail, ct).ConfigureAwait(false);

            using var closeTimeout = new CancellationTokenSource(500);
            if (socket.State == WebSocketState.Open)
                await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "broadcast ended", closeTimeout.Token).ConfigureAwait(false);
        }
        finally { _stop.Cancel(); }
    }

    async Task HeartbeatAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(1000, ct).ConfigureAwait(false);
            var sync = server.Synchronization.GetState(server.NowMs);
            SendControl(new
            {
                type = "timeline",
                serverMs = server.NowMs,
                audio = server.AudioSnapshot,
                nowPlaying = server.NowPlaying,
                hostControl = server.HostControl,
                sync = new
                {
                    enabled = server.Options.SyncEnabled,
                    targetMs = sync.TargetMs,
                    playoutTargetMs = sync.PlayoutTargetMs,
                    desiredMs = sync.DesiredMs,
                    direction = sync.Direction,
                    referenceDevice = sync.ReferenceDevice,
                    measuredDevices = sync.MeasuredDevices,
                    maximumMs = sync.MaximumMs
                }
            });
        }
    }
}

using System.Buffers.Binary;
using System.Diagnostics;
using System.Net.Http.Headers;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Concentus;
using DormCast.Audio;
using DormCast.Hosting;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace DormCast.Receiving;

public sealed record ReceiverSnapshot(
    string State,
    string Detail,
    string RoomName,
    bool Connected,
    bool Locked,
    bool Paused,
    bool SyncEnabled,
    double TargetMs,
    double PlayoutTargetMs,
    double? AlignmentErrorMs,
    double? ClockRttMs,
    double OutputLatencyMs,
    int HardwareCorrectionMs,
    string ReferenceDevice,
    NowPlayingInfo NowPlaying,
    HostControlState HostControl,
    string? LastControlFeedback);

// Native Windows timeline receiver over ws://{host}:{port}/stream.
// Receives raw encoded Opus frames tagged with 48kHz source timestamps, synchronizes to the
// host monotonic clock, and drives the chosen physical WASAPI speaker directly at TargetMs.
public sealed class NativeTimelineReceiver : IAsyncDisposable
{
    static readonly JsonSerializerOptions JsonOptions = new() { PropertyNameCaseInsensitive = true };

    readonly SavedReceiverRoom _room;
    readonly string _clientName;
    readonly TimelineClock _clock = new();
    readonly TimelinePcmBuffer _buffer = new(48000 * 4);
    readonly IOpusDecoder _decoder = OpusCodecFactory.CreateDecoder(48000, 2);
    readonly object _decodeGate = new();
    readonly float[] _decodedPcm = new float[1920 * 2];
    readonly CancellationTokenSource _stop = new();
    readonly HttpClient _http = new(new HttpClientHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(6) };

    ClientWebSocket? _activeSocket;
    readonly SemaphoreSlim _sendLock = new(1);
    Task? _networkTask;
    Thread? _renderThread;

    string? _outputDeviceId;
    string? _coverToken;
    int _hardwareCorrectionMs;
    volatile bool _paused;
    volatile bool _connected;
    volatile bool _locked;
    volatile bool _ended;
    volatile bool _syncEnabled = true;
    volatile int _timelineStartMs = AudioEngine.TimelineStartMs;
    long _receivedFrames;
    long _renderTicks;
    long _snapCount;
    double _targetMs = 250;
    double _playoutTargetMs = 250;
    double _outputLatencyMs;
    double? _alignmentErrorMs;
    string _state = "正在连接";
    string _detail = "正在连接广播主机…";
    string _roomName;
    string _referenceDevice = "等待测量";
    NowPlayingInfo _nowPlaying = NowPlayingInfo.Empty;
    HostControlState _hostControl = new(false, new(false, 0.5f, false, null));
    string? _lastControlFeedback;
    long _lastControlFeedbackAt;
    readonly object _stateGate = new();

    static double LocalMs => Stopwatch.GetTimestamp() * 1000.0 / Stopwatch.Frequency;

    public NativeTimelineReceiver(SavedReceiverRoom room, string? outputDeviceId, int hardwareCorrectionMs = 0, string? clientName = null)
    {
        _room = room;
        _roomName = string.IsNullOrWhiteSpace(room.Name) ? room.Host : room.Name;
        _outputDeviceId = outputDeviceId;
        _hardwareCorrectionMs = Math.Clamp(hardwareCorrectionMs, 0, 1000);
        _clientName = string.IsNullOrWhiteSpace(clientName) ? $"Windows 接收端 ({Environment.MachineName})" : clientName;
    }

    public SavedReceiverRoom Room => _room;
    public long RenderTicks => Interlocked.Read(ref _renderTicks);
    public long SnapCount => Interlocked.Read(ref _snapCount);

    public void Start()
    {
        if (_networkTask != null) return;
        _networkTask = Task.Run(NetworkLoopAsync);
        _renderThread = new Thread(RenderLoop)
        {
            IsBackground = true,
            Name = "DormCast.ReceiverRender",
            Priority = ThreadPriority.AboveNormal
        };
        _renderThread.Start();
    }

    public void SetPaused(bool paused)
    {
        _paused = paused;
        if (paused)
        {
            _locked = false;
            lock (_stateGate)
            {
                _state = _connected ? "已暂停" : _state;
                _detail = "已暂停收听";
            }
            _ = SendSyncReportAsync(playing: false);
        }
        else
        {
            lock (_stateGate)
            {
                if (_connected)
                {
                    _state = "正在同步";
                    _detail = "重新对齐时间线…";
                }
            }
        }
    }

    public void SetOutputDevice(string? outputDeviceId)
    {
        lock (_stateGate)
        {
            if (_outputDeviceId == outputDeviceId) return;
            _outputDeviceId = outputDeviceId;
            _locked = false;
        }
    }

    public void SetHardwareCorrectionMs(int ms) => Interlocked.Exchange(ref _hardwareCorrectionMs, Math.Clamp(ms, 0, 1000));

    public ReceiverSnapshot Snapshot()
    {
        lock (_stateGate)
        {
            var feedback = _lastControlFeedback != null && Stopwatch.GetElapsedTime(_lastControlFeedbackAt).TotalSeconds < 3.0
                ? _lastControlFeedback
                : null;
            return new ReceiverSnapshot(
                _state,
                _detail,
                _roomName,
                _connected,
                _locked,
                _paused,
                _syncEnabled,
                _targetMs,
                _playoutTargetMs,
                _alignmentErrorMs,
                _clock.Best?.RttMs,
                _outputLatencyMs,
                Volatile.Read(ref _hardwareCorrectionMs),
                _referenceDevice,
                _nowPlaying,
                _hostControl,
                feedback);
        }
    }

    public Task SendControlAsync(string action, float? level = null, float? delta = null, bool? muted = null, double? position = null) =>
        SendJsonAsync(new { type = "control", action, level, delta, muted, position });

    public async Task<byte[]?> FetchCoverAsync(string revision, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(revision)) return null;
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, $"http://{_room.Host}:{_room.Port}/cover/{Uri.EscapeDataString(revision)}");
            var authToken = !string.IsNullOrWhiteSpace(_room.Token) ? _room.Token : Volatile.Read(ref _coverToken);
            if (!string.IsNullOrWhiteSpace(authToken))
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", authToken);
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        }
        catch { return null; }
    }

    async Task SendJsonAsync(object payload)
    {
        var socket = Volatile.Read(ref _activeSocket);
        if (socket == null || socket.State != WebSocketState.Open) return;
        await _sendLock.WaitAsync(_stop.Token).ConfigureAwait(false);
        try
        {
            if (socket.State != WebSocketState.Open) return;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            timeout.CancelAfter(2000);
            await socket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(payload), WebSocketMessageType.Text, true, timeout.Token).ConfigureAwait(false);
        }
        catch { }
        finally { _sendLock.Release(); }
    }

    Task SendSyncReportAsync(bool playing)
    {
        var best = _clock.Best;
        double? naturalMs = null;
        double? err;
        double outLat;
        var hw = Volatile.Read(ref _hardwareCorrectionMs);
        lock (_stateGate)
        {
            outLat = _outputLatencyMs;
            err = _alignmentErrorMs;
        }
        if (playing && best != null && outLat > 0)
            naturalMs = outLat + hw + best.RttMs / 2.0 + _timelineStartMs;

        return SendJsonAsync(new
        {
            type = "sync-report",
            data = new
            {
                playing = playing && naturalMs.HasValue,
                naturalMs = naturalMs ?? 0,
                uncertaintyMs = best?.RttMs / 2.0 ?? 5.0,
                outputLatencyMs = outLat,
                hardwareCorrectionMs = hw,
                clockRttMs = best?.RttMs,
                clockUncertaintyMs = best?.RttMs / 2.0,
                alignmentErrorMs = err,
                compensationOwner = "native-timeline"
            }
        });
    }

    async Task NetworkLoopAsync()
    {
        var retries = 0;
        var receiveBuffer = new byte[65536];
        while (!_stop.IsCancellationRequested && !_ended)
        {
            ClientWebSocket? socket = null;
            using var sessionCts = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            try
            {
                socket = new ClientWebSocket();
                socket.Options.Proxy = null;
                socket.Options.SetRequestHeader("Origin", $"http://{_room.Host}:{_room.Port}");
                using (var connectTimeout = CancellationTokenSource.CreateLinkedTokenSource(sessionCts.Token))
                {
                    connectTimeout.CancelAfter(TimeSpan.FromSeconds(6));
                    await socket.ConnectAsync(new Uri($"ws://{_room.Host}:{_room.Port}/stream"), connectTimeout.Token).ConfigureAwait(false);
                }

                Volatile.Write(ref _activeSocket, socket);
                _clock.Clear();
                _buffer.Clear();
                Interlocked.Exchange(ref _receivedFrames, 0);
                _locked = false;

                await SendJsonAsync(new { type = "hello", token = _room.Token ?? "", name = _clientName }).ConfigureAwait(false);

                var pingTask = Task.Run(() => PingLoopAsync(sessionCts.Token), sessionCts.Token);
                var reportTask = Task.Run(() => ReportLoopAsync(sessionCts.Token), sessionCts.Token);

                while (!sessionCts.IsCancellationRequested && socket.State == WebSocketState.Open)
                {
                    var len = 0;
                    ValueWebSocketReceiveResult result;
                    do
                    {
                        if (len == receiveBuffer.Length) throw new InvalidDataException("WebSocket message too large");
                        result = await socket.ReceiveAsync(receiveBuffer.AsMemory(len), sessionCts.Token).ConfigureAwait(false);
                        len += result.Count;
                    } while (!result.EndOfMessage);

                    if (result.MessageType == WebSocketMessageType.Close)
                    {
                        if (socket.CloseStatus == WebSocketCloseStatus.PolicyViolation)
                        {
                            _ended = true;
                            lock (_stateGate)
                            {
                                _connected = false;
                                _state = "连接被拒绝";
                                _detail = "请重新连接广播主机";
                            }
                        }
                        break;
                    }

                    if (result.MessageType == WebSocketMessageType.Binary)
                    {
                        HandleBinaryAudioFrame(receiveBuffer.AsSpan(0, len));
                    }
                    else if (result.MessageType == WebSocketMessageType.Text)
                    {
                        using var doc = JsonDocument.Parse(receiveBuffer.AsMemory(0, len));
                        HandleControlMessage(doc.RootElement);
                    }
                }

                retries = 0;
                sessionCts.Cancel();
                try { await Task.WhenAll(pingTask, reportTask).ConfigureAwait(false); } catch { }
            }
            catch (OperationCanceledException) when (_stop.IsCancellationRequested) { break; }
            catch (Exception ex)
            {
                AppLog.Write("Timeline receiver network retry", ex);
                lock (_stateGate)
                {
                    _connected = false;
                    _locked = false;
                    if (!_ended)
                    {
                        _state = "正在重连";
                        _detail = "连接中断，正在重连";
                    }
                }
            }
            finally
            {
                Volatile.Write(ref _activeSocket, null);
                _connected = false;
                _locked = false;
                if (socket != null)
                {
                    try { socket.Abort(); } catch { }
                    socket.Dispose();
                }
            }

            if (_ended || _stop.IsCancellationRequested) break;
            var delayMs = Math.Min(1000 * (1 << Math.Min(retries++, 3)), 8000);
            try { await Task.Delay(delayMs, _stop.Token).ConfigureAwait(false); } catch (OperationCanceledException) { break; }
        }
    }

    async Task PingLoopAsync(CancellationToken ct)
    {
        try
        {
            await SendJsonAsync(new { type = "ping", clientMs = LocalMs }).ConfigureAwait(false);
            while (!ct.IsCancellationRequested)
            {
                var interval = _clock.SampleCount < 6 ? 100 : 1500;
                await Task.Delay(interval, ct).ConfigureAwait(false);
                await SendJsonAsync(new { type = "ping", clientMs = LocalMs }).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { }
    }

    async Task ReportLoopAsync(CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await Task.Delay(500, ct).ConfigureAwait(false);
                if (_connected) await SendSyncReportAsync(!_paused).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { }
    }

    void HandleBinaryAudioFrame(ReadOnlySpan<byte> payload)
    {
        if (payload.Length <= 8) return;
        var rtpTimestamp = BinaryPrimitives.ReadUInt32LittleEndian(payload[..4]);
        var opusBytes = payload[8..];
        var decodedSamples = 0;
        lock (_decodeGate)
        {
            if (_stop.IsCancellationRequested) return;
            decodedSamples = _decoder.Decode(opusBytes, _decodedPcm, 1920, false);
        }
        if (decodedSamples <= 0) return;

        var referenceNowMs = _clock.ServerNowMs(LocalMs);
        var refSample = referenceNowMs is { } sNow
            ? (long)((sNow - _timelineStartMs) * 48.0)
            : unchecked((long)rtpTimestamp);
        var unwrapped = TimelinePcmBuffer.Unwrap(rtpTimestamp, refSample);
        _buffer.Write(unwrapped, _decodedPcm.AsSpan(0, decodedSamples * 2));
        Interlocked.Increment(ref _receivedFrames);
    }

    void HandleControlMessage(JsonElement root)
    {
        var type = root.TryGetProperty("type", out var t) ? t.GetString() : null;
        switch (type)
        {
            case "welcome":
            {
                var name = root.TryGetProperty("name", out var n) ? n.GetString() : null;
                if (root.TryGetProperty("coverToken", out var ct) && ct.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(ct.GetString()))
                    Volatile.Write(ref _coverToken, ct.GetString());
                lock (_stateGate)
                {
                    _connected = true;
                    if (!string.IsNullOrWhiteSpace(name))
                        _roomName = name;
                    _syncEnabled = !root.TryGetProperty("syncEnabled", out var se) || se.GetBoolean();
                    if (root.TryGetProperty("syncTargetMs", out var st) && st.TryGetDouble(out var stv)) _targetMs = stv;
                    if (root.TryGetProperty("playoutTargetMs", out var pt) && pt.TryGetDouble(out var ptv)) _playoutTargetMs = ptv;
                    if (root.TryGetProperty("timelineStartMs", out var ts) && ts.TryGetInt32(out var tsv)) _timelineStartMs = tsv;
                    if (root.TryGetProperty("nowPlaying", out var np)) _nowPlaying = JsonSerializer.Deserialize<NowPlayingInfo>(np.GetRawText(), JsonOptions) ?? NowPlayingInfo.Empty;
                    if (root.TryGetProperty("hostControl", out var hc)) _hostControl = JsonSerializer.Deserialize<HostControlState>(hc.GetRawText(), JsonOptions) ?? _hostControl;
                    _state = _paused ? "已暂停" : "已连接";
                    _detail = _paused ? "已暂停收听" : "正在校时同步…";
                }
                break;
            }
            case "pong":
            {
                var clientMs = root.GetProperty("clientMs").GetDouble();
                var srvRecv = root.GetProperty("serverReceiveMs").GetDouble();
                var srvSend = root.GetProperty("serverSendMs").GetDouble();
                _clock.Observe(clientMs, srvRecv, srvSend, LocalMs);
                break;
            }
            case "timeline":
            {
                lock (_stateGate)
                {
                    if (root.TryGetProperty("sync", out var sync))
                    {
                        if (sync.TryGetProperty("enabled", out var en)) _syncEnabled = en.GetBoolean();
                        if (sync.TryGetProperty("targetMs", out var tg) && tg.TryGetDouble(out var tgv)) _targetMs = tgv;
                        if (sync.TryGetProperty("playoutTargetMs", out var pt) && pt.TryGetDouble(out var ptv)) _playoutTargetMs = ptv;
                        if (sync.TryGetProperty("referenceDevice", out var rd) && rd.ValueKind == JsonValueKind.String)
                            _referenceDevice = rd.GetString() ?? _referenceDevice;
                    }
                    if (root.TryGetProperty("nowPlaying", out var np)) _nowPlaying = JsonSerializer.Deserialize<NowPlayingInfo>(np.GetRawText(), JsonOptions) ?? _nowPlaying;
                    if (root.TryGetProperty("hostControl", out var hc)) _hostControl = JsonSerializer.Deserialize<HostControlState>(hc.GetRawText(), JsonOptions) ?? _hostControl;
                }
                break;
            }
            case "host-state":
            {
                lock (_stateGate)
                {
                    if (root.TryGetProperty("nowPlaying", out var np)) _nowPlaying = JsonSerializer.Deserialize<NowPlayingInfo>(np.GetRawText(), JsonOptions) ?? _nowPlaying;
                    if (root.TryGetProperty("hostControl", out var hc)) _hostControl = JsonSerializer.Deserialize<HostControlState>(hc.GetRawText(), JsonOptions) ?? _hostControl;
                }
                break;
            }
            case "control-result":
            {
                lock (_stateGate)
                {
                    if (root.TryGetProperty("nowPlaying", out var np)) _nowPlaying = JsonSerializer.Deserialize<NowPlayingInfo>(np.GetRawText(), JsonOptions) ?? _nowPlaying;
                    if (root.TryGetProperty("hostControl", out var hc)) _hostControl = JsonSerializer.Deserialize<HostControlState>(hc.GetRawText(), JsonOptions) ?? _hostControl;
                    if (root.TryGetProperty("message", out var msg) && msg.ValueKind == JsonValueKind.String)
                    {
                        _lastControlFeedback = msg.GetString();
                        _lastControlFeedbackAt = Stopwatch.GetTimestamp();
                    }
                }
                break;
            }
            case "ended":
            {
                _ended = true;
                lock (_stateGate)
                {
                    _connected = false;
                    _locked = false;
                    _state = "广播已结束";
                    _detail = root.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.String ? m.GetString() ?? "主机已停止广播" : "主机已停止广播";
                }
                break;
            }
        }
    }

    void RenderLoop()
    {
        var timerRequested = timeBeginPeriod(1) == 0;
        try
        {
            while (!_stop.IsCancellationRequested)
            {
                string? targetDeviceId;
                lock (_stateGate) targetDeviceId = _outputDeviceId;

            try
            {
                using var enumerator = new MMDeviceEnumerator();
                using var device = string.IsNullOrWhiteSpace(targetDeviceId)
                    ? enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia)
                    : enumerator.GetDevice(targetDeviceId);
                var activeId = device.ID;
                var deviceName = device.FriendlyName;
                using var client = device.AudioClient;
                using var ready = new EventWaitHandle(false, EventResetMode.AutoReset);
                client.Initialize(
                    AudioClientShareMode.Shared,
                    AudioClientStreamFlags.EventCallback | AudioClientStreamFlags.AutoConvertPcm | AudioClientStreamFlags.SrcDefaultQuality,
                    200000,
                    0,
                    WaveFormat.CreateIeeeFloatWaveFormat(48000, 2),
                    Guid.Empty);
                client.SetEventHandle(ready.SafeWaitHandle.DangerousGetHandle());
                var streamLatencyMs = client.StreamLatency / 10000.0;
                var render = client.AudioRenderClient;
                var buffer = new float[client.BufferSize * 2];
                var cursor = double.NaN;
                long waitStartedAt = 0;

                try
                {
                    client.Start();
                    var lastDeviceCheck = Environment.TickCount64;
                    long lastDetailAt = 0;
                    while (!_stop.IsCancellationRequested)
                    {
                        lock (_stateGate)
                        {
                            if (_outputDeviceId != targetDeviceId && !string.IsNullOrWhiteSpace(_outputDeviceId) && _outputDeviceId != activeId)
                                break;
                        }
                        var tick = Environment.TickCount64;
                        if (tick - lastDeviceCheck >= 1000)
                        {
                            lastDeviceCheck = tick;
                            if (device.State != DeviceState.Active) break;
                        }

                        ready.WaitOne(10);
                        var padding = client.CurrentPadding;
                        var frames = client.BufferSize - padding;
                        if (frames <= 0) continue;

                        var renderLatencyMs = padding / 48.0 + streamLatencyMs;
                        var reportedOutputMs = streamLatencyMs + client.BufferSize / 96.0;
                        var serverNow = _clock.ServerNowMs(LocalMs);
                        var hw = Volatile.Read(ref _hardwareCorrectionMs);
                        double playoutTarget;
                        bool syncOn;
                        lock (_stateGate)
                        {
                            _outputLatencyMs = reportedOutputMs;
                            playoutTarget = _playoutTargetMs;
                            syncOn = _syncEnabled;
                        }

                        if (!_connected || _paused || serverNow == null || Interlocked.Read(ref _receivedFrames) < 3)
                        {
                            buffer.AsSpan(0, frames * 2).Clear();
                            cursor = double.NaN;
                            _locked = false;
                            waitStartedAt = 0;
                            if (_connected && !_paused)
                            {
                                lock (_stateGate)
                                {
                                    _state = "正在同步";
                                    _detail = serverNow == null ? "正在校准时钟…" : "正在缓冲音频…";
                                    _alignmentErrorMs = null;
                                }
                            }
                        }
                        else
                        {
                            var effectiveTarget = syncOn ? playoutTarget : 120.0;
                            var desired = (serverNow.Value + renderLatencyMs + hw - _timelineStartMs - effectiveTarget) * 48.0;
                            if (!_locked)
                            {
                                if (waitStartedAt == 0) waitStartedAt = Stopwatch.GetTimestamp();
                                var hasTargetSample = _buffer.HasSample((long)Math.Floor(desired));
                                var timedOut = Stopwatch.GetElapsedTime(waitStartedAt).TotalSeconds >= 5.0;
                                if (!hasTargetSample && !timedOut)
                                {
                                    buffer.AsSpan(0, frames * 2).Clear();
                                    lock (_stateGate)
                                    {
                                        _state = "正在同步";
                                        _detail = $"正在缓冲（目标 {Math.Round(effectiveTarget)} ms）";
                                    }
                                }
                                else
                                {
                                    cursor = desired;
                                    _locked = true;
                                    cursor = _buffer.Read(cursor, 1.0, buffer.AsSpan(0, frames * 2));
                                    var fade = Math.Min(frames, 240);
                                    for (var i = 0; i < fade; i++)
                                    {
                                        var g = i / (float)fade;
                                        buffer[i * 2] *= g;
                                        buffer[i * 2 + 1] *= g;
                                    }
                                    lastDetailAt = Environment.TickCount64;
                                    lock (_stateGate)
                                    {
                                        _state = "正在收听";
                                        _detail = $"已同步 · {deviceName}";
                                        _alignmentErrorMs = 0;
                                    }
                                }
                            }
                            else
                            {
                                var step = TimelineClock.ComputePlaybackStep(cursor, desired, out var snap);
                                if (snap) cursor = desired;
                                var errMs = (cursor - desired) / 48.0;
                                cursor = _buffer.Read(cursor, step, buffer.AsSpan(0, frames * 2));
                                if (snap)
                                {
                                    var fade = Math.Min(frames, 240);
                                    for (var i = 0; i < fade; i++)
                                    {
                                        var g = i / (float)fade;
                                        buffer[i * 2] *= g;
                                        buffer[i * 2 + 1] *= g;
                                    }
                                }
                                Interlocked.Increment(ref _renderTicks);
                                if (snap) Interlocked.Increment(ref _snapCount);
                                var updateDetail = snap || tick - lastDetailAt >= 150;
                                if (updateDetail) lastDetailAt = tick;
                                lock (_stateGate)
                                {
                                    _alignmentErrorMs = errMs;
                                    _state = "正在收听";
                                    if (updateDetail)
                                        _detail = $"偏差 {errMs:+0.0;-0.0;0.0} ms · {deviceName}";
                                }
                            }
                        }

                        var pointer = render.GetBuffer(frames);
                        try { Marshal.Copy(buffer, 0, pointer, frames * 2); }
                        finally { render.ReleaseBuffer(frames, AudioClientBufferFlags.None); }
                    }
                }
                finally { try { client.Stop(); } catch { } }
            }
            catch (Exception ex)
            {
                AppLog.Write("Receiver audio output retry", ex);
                lock (_stateGate)
                {
                    if (!_ended)
                    {
                        _state = "输出设备不可用";
                        _detail = "正在重试音频输出…";
                    }
                }
            }

            if (_stop.Token.WaitHandle.WaitOne(400)) break;
            }
        }
        finally
        {
            if (timerRequested) timeEndPeriod(1);
        }
    }

    public async ValueTask DisposeAsync()
    {
        _ended = true;
        _stop.Cancel();
        var socket = Volatile.Read(ref _activeSocket);
        if (socket != null) { try { socket.Abort(); } catch { } }
        if (_networkTask != null) { try { await _networkTask.ConfigureAwait(false); } catch { } }
        if (_renderThread != null && _renderThread.IsAlive)
            await Task.Run(() => _renderThread.Join(2000)).ConfigureAwait(false);
        lock (_decodeGate) _decoder.Dispose();
        _http.Dispose();
        _sendLock.Dispose();
        _stop.Dispose();
    }

    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint period);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint period);
}

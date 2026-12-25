using System.Buffers.Binary;
using System.Net;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Concentus;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Networking;
using DormCast.Receiving;
using DormCast.Updates;

static class TimelineStreamChecks
{
    static void Check(bool condition, string message) { if (!condition) throw new Exception(message); Console.WriteLine("PASS " + message); }

    public static async Task RunAsync()
    {
        // 1. TimelineClock NTP four timestamps & min-RTT selection
        var clock = new TimelineClock();
        for (var i = 0; i < 3; i++)
            Check(clock.Observe(1000 + i * 100, 1510 + i * 100, 1520 + i * 100, 1030 + i * 100), "timeline clock accepts valid probe");
        Check(clock.Ready && Math.Abs(clock.Best!.OffsetMs - 500) < 0.001 && Math.Abs(clock.Best.RttMs - 20) < 0.001,
            "timeline clock computes offset and RTT from four timestamps");
        clock.Observe(1400, 1950, 1960, 1490);
        Check(Math.Abs(clock.Best!.OffsetMs - 500) < 0.001, "timeline clock keeps minimum-RTT estimate against slow queued probes");
        Check(!clock.Observe(2000, 2100, 2200, 1900), "timeline clock rejects inverted probe timestamps");

        // Transient Wi-Fi RTT spikes >100ms coast on last valid offset without dropping lock
        for (var i = 0; i < 3; i++)
            Check(clock.Observe(40000 + i * 200, 40575 + i * 200, 40575 + i * 200, 40150 + i * 200), "timeline clock accepts high-RTT probe");
        Check(clock.Ready && clock.ServerNowMs(45000) is { } coasted && Math.Abs(coasted - 45500) < 0.001,
            "timeline clock coasts on last valid offset during >100ms RTT spikes");
        clock.Clear();
        Check(!clock.Ready && clock.ServerNowMs(45000) == null, "timeline clock Clear resets samples and coasting state");

        // 2. ComputePlaybackStep proportional rate pull & snap threshold
        var slowPull = TimelineClock.ComputePlaybackStep(10000, 10240, out var snap1);
        Check(!snap1 && slowPull > 1.005 && slowPull <= 1.015, "small timeline drift pulls smoothly within ±1.5%");
        var boundedMax = TimelineClock.ComputePlaybackStep(10000, 14800, out var snap2);
        Check(!snap2 && Math.Abs(boundedMax - 1.015) < 0.0001, "rate pull is bounded at 1.5% below snap threshold");
        TimelineClock.ComputePlaybackStep(10000, 18000, out var snap3);
        Check(snap3, "discontinuity >150ms triggers clean timeline snap");

        // 3. TimelinePcmBuffer.HasSample + interpolated read
        var pcm = new TimelinePcmBuffer(256);
        pcm.Write(500, [0.25f, -0.25f, 0.75f, -0.75f]);
        Check(pcm.HasSample(500) && pcm.HasSample(501) && !pcm.HasSample(499) && !pcm.HasSample(502),
            "TimelinePcmBuffer.HasSample tracks exact unwrapped frames");
        var outSamples = new float[2];
        pcm.Read(500.5, 1.0, outSamples);
        Check(Math.Abs(outSamples[0] - 0.5f) < 0.001f && Math.Abs(outSamples[1] + 0.5f) < 0.001f,
            "TimelinePcmBuffer reads linearly interpolated stereo samples");

        // 4. ReceiverRoomStore URL parsing & zero-auth direct rooms
        var tok = new string('b', 64);
        var parsedRoom = ReceiverRoomStore.ParseJoinUrl($"http://192.168.1.50:8080/#join={tok}");
        Check(parsedRoom != null && parsedRoom.Host == "192.168.1.50" && parsedRoom.Port == 8080 && parsedRoom.Token == tok,
            "ReceiverRoomStore parses valid join URL and normalizes token");
        var bareHttpRoom = ReceiverRoomStore.ParseJoinUrl("http://192.168.1.50:8080");
        var bareHostPortRoom = ReceiverRoomStore.ParseJoinUrl("192.168.1.50:8080");
        var directRoom = SavedReceiverRoom.Direct("宿舍 402", "192.168.1.50", 8080);
        Check(bareHttpRoom != null && bareHttpRoom.Host == "192.168.1.50" && bareHttpRoom.Port == 8080 && bareHttpRoom.Token == "",
            "ReceiverRoomStore parses bare http://host:port with empty token");
        Check(bareHostPortRoom != null && bareHostPortRoom.Host == "192.168.1.50" && bareHostPortRoom.Port == 8080 && bareHostPortRoom.Token == "",
            "ReceiverRoomStore parses bare host:port with empty token");
        Check(directRoom.Name == "宿舍 402" && directRoom.Host == "192.168.1.50" && directRoom.Port == 8080 && directRoom.Token == "" && directRoom.JoinUrl == "http://192.168.1.50:8080",
            "SavedReceiverRoom.Direct constructs zero-auth LAN room");
        Check(ReceiverRoomStore.ParseJoinUrl("http://192.168.1.50:8080/#join=short") == null && ReceiverRoomStore.ParseJoinUrl("ftp://192.168.1.50/#join=" + tok) == null,
            "ReceiverRoomStore rejects malformed or non-HTTP join URLs");

        // 5. GitHubReleaseClient APK & Installer asset parser checks
        var fixture = Encoding.UTF8.GetBytes("asset fixture");
        var sha = Convert.ToHexString(SHA256.HashData(fixture)).ToLowerInvariant();
        string MakeReleaseJson(string apkUrl, string exeUrl, bool includeSha = true)
        {
            string Digest() => includeSha ? "sha256:" + sha : "";
            return JsonSerializer.Serialize(new
            {
                draft = false,
                prerelease = false,
                tag_name = "v0.8.0",
                assets = new[]
                {
                    new { name = "DormCast-0.8.0-Setup-x64.exe", size = fixture.Length, browser_download_url = exeUrl, digest = Digest() },
                    new { name = "DormCast-Receiver-0.8.0.apk", size = fixture.Length, browser_download_url = apkUrl, digest = Digest() }
                }
            });
        }
        var validJson = Encoding.UTF8.GetBytes(MakeReleaseJson(
            "https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.0/DormCast-Receiver-0.8.0.apk",
            "https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.0/DormCast-0.8.0-Setup-x64.exe"));
        var apk = GitHubReleaseClient.ParseApk(validJson);
        var exe = GitHubReleaseClient.ParseInstaller(validJson);
        Check(apk != null && apk.Name == "DormCast-Receiver-0.8.0.apk" && apk.Sha256 == sha, "ParseApk extracts official verified APK metadata");
        Check(exe != null && exe.Name == "DormCast-0.8.0-Setup-x64.exe" && exe.Sha256 == sha, "ParseInstaller extracts official verified EXE metadata");
        try { GitHubReleaseClient.ParseApk(Encoding.UTF8.GetBytes(MakeReleaseJson("https://evil.example/a.apk", "https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.0/DormCast-0.8.0-Setup-x64.exe"))); throw new Exception("Foreign APK accepted"); }
        catch (InvalidDataException) { Console.WriteLine("PASS ParseApk rejects foreign URL"); }
        try { GitHubReleaseClient.ParseInstaller(Encoding.UTF8.GetBytes(MakeReleaseJson("https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.0/DormCast-Receiver-0.8.0.apk", "https://github.com/DrivingGodJ/DormCast/releases/download/v0.8.0/DormCast-0.8.0-Setup-x64.exe", includeSha: false))); throw new Exception("Unverified EXE accepted"); }
        catch (InvalidDataException) { Console.WriteLine("PASS ParseInstaller requires SHA-256 digest"); }

        // 6. Live loopback /stream integration test
        var nic = LanInterface.Discover().FirstOrDefault() ?? throw new Exception("No LAN interface for /stream check");
        await using var host = new BroadcastHost();
        var mockCtrl = new MockStreamControl();
        await host.StartAsync(new BroadcastOptions(Port: 18097, RemoteControlEnabled: true), nic, mockCtrl);
        var ipv4 = new Uri(host.IpJoinUrl!);
        var token = ipv4.Fragment[6..];
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(20));

        using (var badSocket = new ClientWebSocket())
        {
            await badSocket.ConnectAsync(new Uri($"ws://{ipv4.Authority}/stream"), deadline.Token);
            await badSocket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", token = new string('0', 64) }), WebSocketMessageType.Text, true, deadline.Token);
            var close = await badSocket.ReceiveAsync(new byte[1024], deadline.Token);
            Check(close.CloseStatus == WebSocketCloseStatus.PolicyViolation, "/stream rejects invalid token with 1008");
            await badSocket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);
        }

        // Zero-auth same-LAN /stream join: empty token receives welcome (with coverToken) and binary audio frames
        using (var openSocket = new ClientWebSocket())
        {
            await openSocket.ConnectAsync(new Uri($"ws://{ipv4.Authority}/stream"), deadline.Token);
            await openSocket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", token = "", name = "免密发现测试" }), WebSocketMessageType.Text, true, deadline.Token);
            var openBuf = new byte[65536];
            var openWelcome = false;
            var openCoverToken = "";
            var openBinaryFrames = 0;
            while (!(openWelcome && openBinaryFrames >= 2))
            {
                var openLen = 0;
                ValueWebSocketReceiveResult r;
                do
                {
                    r = await openSocket.ReceiveAsync(openBuf.AsMemory(openLen), deadline.Token);
                    openLen += r.Count;
                } while (!r.EndOfMessage);
                if (r.MessageType == WebSocketMessageType.Close)
                    throw new Exception("Zero-auth LAN /stream closed unexpectedly");
                if (r.MessageType == WebSocketMessageType.Binary)
                {
                    if (openLen > 8) openBinaryFrames++;
                }
                else if (r.MessageType == WebSocketMessageType.Text)
                {
                    using var doc = JsonDocument.Parse(openBuf.AsMemory(0, openLen));
                    if (doc.RootElement.GetProperty("type").GetString() == "welcome")
                    {
                        openCoverToken = doc.RootElement.TryGetProperty("coverToken", out var ctProp) ? ctProp.GetString() ?? "" : "";
                        openWelcome = true;
                    }
                }
            }
            Check(openWelcome && openCoverToken.Length == 64 && openBinaryFrames >= 2,
                "/stream allows zero-auth LAN hello, provides coverToken in welcome, and streams binary audio");
            await openSocket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);
        }

        using var ws = new ClientWebSocket();
        await ws.ConnectAsync(new Uri($"ws://{ipv4.Authority}/stream"), deadline.Token);
        await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", token, name = "原生时间轴检查" }), WebSocketMessageType.Text, true, deadline.Token);

        var rxBuf = new byte[65536];
        async Task<(WebSocketMessageType Type, int Length)> RecvAsync()
        {
            var len = 0;
            ValueWebSocketReceiveResult r;
            do
            {
                r = await ws.ReceiveAsync(rxBuf.AsMemory(len), deadline.Token);
                len += r.Count;
            } while (!r.EndOfMessage);
            return (r.MessageType, len);
        }

        var gotWelcome = false;
        var gotPong = false;
        var gotControl = false;
        var gotSeek = false;
        var binaryDecodedCount = 0;
        var sentPing = false;
        var sentReport = false;
        var sentControl = false;
        var sentSeek = false;
        using var decoder = OpusCodecFactory.CreateDecoder(48000, 2);
        var pcmScratch = new float[1920 * 2];

        while (!(gotWelcome && gotPong && gotControl && gotSeek && binaryDecodedCount >= 3))
        {
            var (msgType, len) = await RecvAsync();
            if (msgType == WebSocketMessageType.Binary)
            {
                Check(len > 8, "binary /stream frame includes 8-byte header + Opus payload");
                var duration = BinaryPrimitives.ReadUInt32LittleEndian(rxBuf.AsSpan(4, 4));
                Check(duration == 960, $"binary /stream frame duration is 20ms (960 samples, actual {duration})");
                var decoded = decoder.Decode(rxBuf.AsSpan(8, len - 8), pcmScratch, 1920, false);
                Check(decoded == 960, $"Opus decoder decodes /stream frame cleanly ({decoded} samples)");
                binaryDecodedCount++;
            }
            else if (msgType == WebSocketMessageType.Text)
            {
                using var doc = JsonDocument.Parse(rxBuf.AsMemory(0, len));
                var root = doc.RootElement;
                switch (root.GetProperty("type").GetString())
                {
                    case "welcome":
                        Check(root.GetProperty("protocol").GetString() == "timeline-v1" && root.GetProperty("bitrate").GetInt32() == 256000,
                            "/stream welcome advertises timeline-v1 protocol and 256kbps Opus");
                        gotWelcome = true;
                        break;
                    case "pong":
                        Check(root.TryGetProperty("serverReceiveMs", out _) && root.TryGetProperty("serverSendMs", out _),
                            "/stream responds to ping with four-timestamp pong");
                        gotPong = true;
                        break;
                    case "control-result":
                        var ctrlAction = root.GetProperty("action").GetString();
                        if (ctrlAction == "play")
                        {
                            Check(root.GetProperty("ok").GetBoolean() && mockCtrl.PlayCalled,
                                "/stream forwards host control commands and returns control-result");
                            gotControl = true;
                        }
                        else if (ctrlAction == "seek")
                        {
                            Check(root.GetProperty("ok").GetBoolean()
                                && mockCtrl.SeekCalled
                                && Math.Abs(mockCtrl.LastSeekPosition - 64.25) < 0.001
                                && Math.Abs(root.GetProperty("nowPlaying").GetProperty("PositionSeconds").GetDouble() - 64.25) < 0.001,
                                "/stream forwards seek control with position and returns updated nowPlaying");
                            gotSeek = true;
                        }
                        break;
                }
            }

            if (gotWelcome && !sentPing)
            {
                sentPing = true;
                await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "ping", clientMs = 1234.5 }), WebSocketMessageType.Text, true, deadline.Token);
            }
            if (gotWelcome && !sentReport)
            {
                sentReport = true;
                await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "sync-report", data = new { playing = true, naturalMs = 140.0, uncertaintyMs = 2.0 } }), WebSocketMessageType.Text, true, deadline.Token);
            }
            if (gotWelcome && !sentControl)
            {
                sentControl = true;
                await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "control", action = "play" }), WebSocketMessageType.Text, true, deadline.Token);
            }
            if (gotWelcome && !sentSeek)
            {
                sentSeek = true;
                await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "control", action = "seek", position = 64.25 }), WebSocketMessageType.Text, true, deadline.Token);
            }
        }

        // Sustained streaming regression: receive >= 30 consecutive 20ms binary Opus frames (~600ms)
        // with no intermittent disconnects, verify continuous monotonic timestamps, then ping/pong again.
        var sustainedFrames = 0;
        uint? prevRtpTs = null;
        while (sustainedFrames < 30)
        {
            var (msgType, len) = await RecvAsync();
            if (msgType == WebSocketMessageType.Close)
                throw new Exception($"/stream closed prematurely after {sustainedFrames} sustained frames");
            if (msgType != WebSocketMessageType.Binary) continue;
            Check(len > 8, $"sustained binary frame #{sustainedFrames} includes payload");
            var ts = BinaryPrimitives.ReadUInt32LittleEndian(rxBuf.AsSpan(0, 4));
            var duration = BinaryPrimitives.ReadUInt32LittleEndian(rxBuf.AsSpan(4, 4));
            Check(duration == 960, $"sustained frame #{sustainedFrames} has 960-sample duration");
            if (prevRtpTs.HasValue)
                Check(ts == unchecked(prevRtpTs.Value + 960), $"sustained frame #{sustainedFrames} rtpTimestamp increments by 960 ({prevRtpTs.Value} -> {ts})");
            prevRtpTs = ts;
            var decoded = decoder.Decode(rxBuf.AsSpan(8, len - 8), pcmScratch, 1920, false);
            Check(decoded == 960, $"sustained frame #{sustainedFrames} decodes cleanly");
            sustainedFrames++;
        }
        Console.WriteLine($"PASS sustained /stream delivered {sustainedFrames} uninterrupted consecutive frames");

        await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "ping", clientMs = 5678.0 }), WebSocketMessageType.Text, true, deadline.Token);
        var gotFollowUpPong = false;
        while (!gotFollowUpPong)
        {
            var (msgType, len) = await RecvAsync();
            if (msgType != WebSocketMessageType.Text) continue;
            using var doc = JsonDocument.Parse(rxBuf.AsMemory(0, len));
            var root = doc.RootElement;
            if (root.GetProperty("type").GetString() == "pong" && Math.Abs(root.GetProperty("clientMs").GetDouble() - 5678.0) < 0.001)
                gotFollowUpPong = true;
        }
        Check(gotFollowUpPong, "/stream control channel remains responsive after sustained audio streaming");

        await Task.Delay(120, deadline.Token);
        var clients = host.Clients.Select(c => JsonSerializer.SerializeToElement(c)).ToArray();
        Check(clients.Any(c => c.GetProperty("state").GetString() == "原生时间轴"),
            "host client snapshot reports connected /stream session as 原生时间轴");

        await ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);

        var phys = AudioDevices.ResolvePhysicalOutput(null);
        if (phys != null)
        {
            var rxRoom = ReceiverRoomStore.ParseJoinUrl(host.IpJoinUrl!) ?? throw new Exception("Invalid host IP join URL");
            await using var rx = new NativeTimelineReceiver(rxRoom, phys.Id, 0, "Render cadence check");
            rx.Start();
            var lockDeadline = DateTime.UtcNow.AddSeconds(4);
            while (!rx.Snapshot().Locked && DateTime.UtcNow < lockDeadline)
                await Task.Delay(50, deadline.Token);
            Check(rx.Snapshot().Locked, $"NativeTimelineReceiver locks onto live /stream loop ({rx.Snapshot().Detail})");

            var ticksBefore = rx.RenderTicks;
            var snapsBefore = rx.SnapCount;
            await Task.Delay(500, deadline.Token);
            var ticksAfter = rx.RenderTicks;
            var snapsAfter = rx.SnapCount;
            var snap = rx.Snapshot();
            var tickDelta = ticksAfter - ticksBefore;
            var snapDelta = snapsAfter - snapsBefore;
            Check(tickDelta >= 30, $"NativeTimelineReceiver maintains ~10ms WASAPI cadence ({tickDelta} ticks in 500ms)");
            Check(snapDelta <= 1, $"NativeTimelineReceiver plays continuously without COM-stall snaps ({snapDelta} snaps in 500ms)");
            Check(snap.Connected && snap.Locked && snap.AlignmentErrorMs is { } alignErr && Math.Abs(alignErr) < 30.0,
                $"NativeTimelineReceiver stays tightly aligned (err={snap.AlignmentErrorMs:0.0} ms)");
        }

        await host.StopAsync();

        // /stream with RemoteControlEnabled = false rejects seek and reports Volume.Available = false
        await using (var disabledHost = new BroadcastHost())
        {
            var disabledCtrl = new MockStreamControl(enabled: false);
            await disabledHost.StartAsync(new BroadcastOptions(Port: 18099, RemoteControlEnabled: false), nic, disabledCtrl);
            var disabledUri = new Uri(disabledHost.IpJoinUrl!);
            using var dws = new ClientWebSocket();
            await dws.ConnectAsync(new Uri($"ws://{disabledUri.Authority}/stream"), deadline.Token);
            await dws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", token = disabledUri.Fragment[6..], name = "禁用控制检查" }), WebSocketMessageType.Text, true, deadline.Token);
            var gotDisabledWelcome = false;
            var gotDisabledSeek = false;
            var dBuf = new byte[65536];
            while (!(gotDisabledWelcome && gotDisabledSeek))
            {
                var dLen = 0;
                ValueWebSocketReceiveResult r;
                do
                {
                    r = await dws.ReceiveAsync(dBuf.AsMemory(dLen), deadline.Token);
                    dLen += r.Count;
                } while (!r.EndOfMessage);
                if (r.MessageType != WebSocketMessageType.Text) continue;
                using var doc = JsonDocument.Parse(dBuf.AsMemory(0, dLen));
                var root = doc.RootElement;
                var msgType = root.GetProperty("type").GetString();
                if (msgType == "welcome")
                {
                    var hc = root.GetProperty("hostControl");
                    Check(!hc.GetProperty("Enabled").GetBoolean() && !hc.GetProperty("Volume").GetProperty("Available").GetBoolean(),
                        "/stream welcome reports Enabled=false and Volume.Available=false when remote control disabled");
                    gotDisabledWelcome = true;
                    await dws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "control", action = "seek", position = 30.0 }), WebSocketMessageType.Text, true, deadline.Token);
                }
                else if (msgType == "control-result" && root.GetProperty("action").GetString() == "seek")
                {
                    Check(!root.GetProperty("ok").GetBoolean() && !disabledCtrl.SeekCalled,
                        "/stream rejects seek command when RemoteControlEnabled is false");
                    gotDisabledSeek = true;
                }
            }
            await dws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);
            await disabledHost.StopAsync();
        }
        Check(true, "/stream integration check shuts down cleanly");
    }

    sealed class MockStreamControl(bool enabled = true) : IHostController
    {
        double _position = 10;
        long _positionUpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        public bool PlayCalled { get; private set; }
        public bool SeekCalled { get; private set; }
        public double LastSeekPosition { get; private set; }
        public NowPlayingInfo NowPlaying => new("Stream Track", "Stream Artist", "Stream Album", "stream.app", true, null, _position, 240, true, true, true, true, true, true, true, _positionUpdatedAt);
        public HostControlState ControlState => new(enabled, new(enabled, 0.5f, false, enabled ? "Mock Speaker" : null));
        public event Action? StateChanged { add { } remove { } }
        public void Start() { }
        public CoverImage? Cover(string revision) => null;
        public Task<HostControlResult> ExecuteAsync(string action, float? level, float? delta, bool? muted, double? position = null, CancellationToken ct = default)
        {
            if (!enabled)
                return Task.FromResult(new HostControlResult(false, action, "主机未开启浏览器远程控制", ControlState, NowPlaying));
            if (action == "play") PlayCalled = true;
            if (action == "seek")
            {
                if (position is not { } sec || !double.IsFinite(sec) || sec < 0)
                    return Task.FromResult(new HostControlResult(false, action, "进度时间无效", ControlState, NowPlaying));
                SeekCalled = true;
                LastSeekPosition = Math.Clamp(sec, 0, 240);
                _position = LastSeekPosition;
                _positionUpdatedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            }
            return Task.FromResult(new HostControlResult(true, action, "已执行", ControlState, NowPlaying));
        }
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }
}

using System.Buffers.Binary;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text.Json;
using Concentus;
using SIPSorcery.Net;
using SIPSorceryMedia.Abstractions;
using DormCast.Audio;
using DormCast.Hosting;
using DormCast.Networking;
using DormCast.Receiving;

static class TailnetChecks
{
    static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
        Console.WriteLine("PASS " + message);
    }

    // A receive-only WebRTC endpoint exercising the same WebSocket offer/answer as the web player.
    // Decode packets in memory to avoid feeding audio back into local WASAPI.
    static async Task VerifyWebRtcAsync(ClientWebSocket signal, IPAddress tunnel, CancellationToken ct)
    {
        using var peer = new RTCPeerConnection(new RTCConfiguration {
            iceServers = [], X_BindAddress = tunnel, X_ICEIncludeAllInterfaceAddresses = false, X_UseRtpFeedbackProfile = true
        });
        peer.addTrack(new MediaStreamTrack(new AudioFormat(111, "opus", 48000, 2, "stereo=1;sprop-stereo=1"), MediaStreamStatusEnum.RecvOnly));
        var completed = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var decoder = OpusCodecFactory.CreateDecoder(48000, 2);
        var pcm = new float[3840];
        var decoded = 0;
        peer.OnRtpPacketReceived += (remote, media, packet) =>
        {
            if (media != SDPMediaTypesEnum.audio || completed.Task.IsCompleted) return;
            try
            {
                if (!remote.Address.Equals(tunnel)) throw new Exception("WebRTC used another adapter");
                if (decoder.Decode(packet.Payload, pcm, 1920, false) == 960 && ++decoded >= 25)
                    completed.TrySetResult(decoded);
            }
            catch (Exception ex) { completed.TrySetException(ex); }
        };
        while (peer.iceGatheringState != RTCIceGatheringState.complete) await Task.Delay(20, ct);
        var offer = peer.createOffer(null);
        await peer.setLocalDescription(offer);
        await signal.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "offer", sdp = offer.sdp }), WebSocketMessageType.Text, true, ct);
        var buffer = new byte[65536];
        while (true)
        {
            var result = await signal.ReceiveAsync(buffer, ct);
            if (result.MessageType == WebSocketMessageType.Close) throw new Exception($"WebRTC rejected: {result.CloseStatus}");
            using var reply = JsonDocument.Parse(buffer.AsMemory(0, result.Count));
            if (reply.RootElement.GetProperty("type").GetString() != "answer") continue;
            var sdp = reply.RootElement.GetProperty("sdp").GetString()!;
            var candidates = sdp.Split('\n').Where(l => l.StartsWith("a=candidate:")).ToArray();
            Check(candidates.Length > 0 && candidates.All(l => l.Contains($" {tunnel} ")), "WebRTC only advertises its bound Tailnet IP");
            Check(peer.setRemoteDescription(new RTCSessionDescriptionInit { type = RTCSdpType.answer, sdp = sdp }) == SetDescriptionResultEnum.OK,
                "WebRTC accepts SDP answer");
            break;
        }
        var count = await completed.Task.WaitAsync(TimeSpan.FromSeconds(8), ct);
        Check(count == 25, "WebRTC decoded 25 live Opus packets via ICE/DTLS-SRTP on the Tailscale interface");
        peer.Close("done");
    }

    public static async Task RunAsync()
    {
        // 1. TailnetInterface.IsTailnet boundary cases (100.64.0.0/10)
        Check(TailnetInterface.IsTailnet(IPAddress.Parse("100.64.0.0")), "IsTailnet accepts lower bound 100.64.0.0");
        Check(TailnetInterface.IsTailnet(IPAddress.Parse("100.127.255.255")), "IsTailnet accepts upper bound 100.127.255.255");
        Check(TailnetInterface.IsTailnet(IPAddress.Parse("100.85.12.34")), "IsTailnet accepts mid-range Tailscale IPv4");
        Check(!TailnetInterface.IsTailnet(IPAddress.Parse("100.63.255.255")), "IsTailnet rejects 100.63.255.255 just below /10");
        Check(!TailnetInterface.IsTailnet(IPAddress.Parse("100.128.0.0")), "IsTailnet rejects 100.128.0.0 just above /10");
        Check(!TailnetInterface.IsTailnet(IPAddress.Parse("10.0.0.1"))
            && !TailnetInterface.IsTailnet(IPAddress.Parse("172.16.0.1"))
            && !TailnetInterface.IsTailnet(IPAddress.Parse("192.168.3.100")), "IsTailnet rejects RFC 1918 private addresses");
        Check(!TailnetInterface.IsTailnet(IPAddress.Parse("127.0.0.1"))
            && !TailnetInterface.IsTailnet(IPAddress.IPv6Loopback)
            && !TailnetInterface.IsTailnet(IPAddress.Parse("8.8.8.8"))
            && !TailnetInterface.IsTailnet(IPAddress.Parse("169.254.1.1"))
            && !TailnetInterface.IsTailnet(IPAddress.Parse("fd7a:115c:a1e0::1"))
            && !TailnetInterface.IsTailnet(null), "IsTailnet rejects loopback, public, link-local, IPv6, and null");
        Check(TailnetInterface.IsTailnet(IPAddress.Parse("::ffff:100.64.0.1"))
            && TailnetInterface.IsTailnet(IPAddress.Parse("::ffff:100.127.255.254"))
            && !TailnetInterface.IsTailnet(IPAddress.Parse("::ffff:100.63.255.255"))
            && !TailnetInterface.IsTailnet(IPAddress.Parse("::ffff:192.168.3.100")),
            "IsTailnet maps IPv4-mapped IPv6 before evaluating 100.64.0.0/10");

        // 2. IsTailscaleAdapter & ToString
        Check(TailnetInterface.IsTailscaleAdapter("Tailscale", "Tunnel")
            && TailnetInterface.IsTailscaleAdapter("utun4", "Tailscale Tunnel")
            && TailnetInterface.IsTailscaleAdapter("tailscale0", null)
            && !TailnetInterface.IsTailscaleAdapter("WLAN", "Intel Wi-Fi 7")
            && !TailnetInterface.IsTailscaleAdapter("Mihomo", "Meta Tunnel")
            && !TailnetInterface.IsTailscaleAdapter("notTailscale", "Other VPN")
            && !TailnetInterface.IsTailscaleAdapter(null, null),
            "IsTailscaleAdapter matches Tailscale adapter name or description case-insensitively");
        var sampleTailnet = new TailnetInterface("ts-1", "Tailscale", IPAddress.Parse("100.85.12.34"));
        Check(sampleTailnet.ToString() == "Tailscale  ·  100.85.12.34", "TailnetInterface.ToString matches display contract");

        // 3. LanInterface.IsPrivate stays strictly RFC 1918
        var sampleLan = new LanInterface("lan-1", "WLAN", IPAddress.Parse("192.168.3.100"), IPAddress.Parse("255.255.255.0"), true, true);
        Check(!LanInterface.IsPrivate(IPAddress.Parse("100.64.0.1"))
            && !LanInterface.IsPrivate(IPAddress.Parse("100.85.12.34"))
            && !LanInterface.IsPrivate(IPAddress.Parse("100.127.255.254"))
            && !sampleLan.Contains(IPAddress.Parse("100.85.12.34"))
            && LanInterface.IsPrivate(IPAddress.Parse("192.168.3.100")),
            "LanInterface.IsPrivate strictly excludes 100.64.0.0/10");

        // 4. BroadcastOptions default & legacy JSON compatibility
        var defaultOpts = new BroadcastOptions();
        Check(!defaultOpts.TailnetEnabled, "BroadcastOptions defaults TailnetEnabled to false");
        var legacyJson = """{"Name":"宿舍之音","Port":8080,"FrameMs":20,"BufferMs":60,"SyncEnabled":true,"HostPlayback":false,"RemoteControlEnabled":true}""";
        var migrated = JsonSerializer.Deserialize<BroadcastOptions>(legacyJson)!;
        Check(!migrated.TailnetEnabled && migrated.RemoteControlEnabled, "legacy settings.json deserializes TailnetEnabled as false");
        var enabledRoundTrip = JsonSerializer.Deserialize<BroadcastOptions>(JsonSerializer.Serialize(new BroadcastOptions(TailnetEnabled: true)))!;
        Check(enabledRoundTrip.TailnetEnabled, "BroadcastOptions round-trips TailnetEnabled=true");

        // 5. ReceiverRoomStore.ParseJoinUrl handles Tailnet join URLs
        var tok = new string('a', 32) + new string('F', 32);
        var parsedTs = ReceiverRoomStore.ParseJoinUrl($"http://100.85.12.34:8080/#join={tok}");
        Check(parsedTs != null
            && parsedTs.Host == "100.85.12.34"
            && parsedTs.Port == 8080
            && parsedTs.Token == tok.ToLowerInvariant()
            && parsedTs.JoinUrl == $"http://100.85.12.34:8080/#join={tok.ToLowerInvariant()}",
            "ReceiverRoomStore.ParseJoinUrl parses Tailnet join URL with 64-hex token");

        // 6. BroadcastServer constructor rejects non-Tailnet address
        using (var dummyAudio = new AudioEngine(20))
        {
            foreach (var badIp in new[] { "192.168.3.100", "127.0.0.1", "8.8.8.8", "100.63.255.255", "100.128.0.0" })
            {
                try
                {
                    _ = new BroadcastServer(new BroadcastOptions(Port: 18089, TailnetEnabled: true), sampleLan, dummyAudio, null,
                        new TailnetInterface("bad", "Tailscale", IPAddress.Parse(badIp)));
                    throw new Exception($"BroadcastServer accepted non-Tailnet IP {badIp}");
                }
                catch (ArgumentException) { }
            }
            Console.WriteLine("PASS BroadcastServer rejects non-100.64.0.0/10 Tailnet addresses");
            try
            {
                _ = new BroadcastServer(defaultOpts, sampleLan, dummyAudio, null, sampleTailnet);
                throw new Exception("BroadcastServer accepted Tailnet without opt-in");
            }
            catch (ArgumentException) { Check(true, "Tailnet requires explicit opt-in"); }
        }

        // 7. Full per-listener policy matrix
        const string lanHost = "dormcast-0123456789abcdef.local";
        const int port = 8080;
        var lanIp = sampleLan.Address;
        var lanPeer = IPAddress.Parse("192.168.3.42");
        var tsIp = sampleTailnet.Address;
        var tsPeer = IPAddress.Parse("100.100.42.7");

        BroadcastServer.ListenerAccess Eval(IPAddress? local, IPAddress? remote, string? host, int? hostPort, string? path, TailnetInterface? ts) =>
            BroadcastServer.EvaluateRequestPolicy(local, remote, host, hostPort, path, sampleLan, lanHost, port, ts);

        // LAN listener allows LAN remote + LAN IP or .local host across routes
        Check(Eval(lanIp, lanPeer, lanIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Lan, "policy: LAN listener allows LAN IP root");
        Check(Eval(lanIp, IPAddress.Parse("::ffff:192.168.3.42"), lanHost, port, "/signal", sampleTailnet) == BroadcastServer.ListenerAccess.Lan, "policy: LAN listener allows IPv4-mapped LAN peer + .local /signal");
        Check(Eval(lanIp, lanPeer, lanIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Lan, "policy: LAN listener allows LAN /stream");
        Check(Eval(lanIp, lanPeer, lanIp.ToString(), port, "/cover/rev", sampleTailnet) == BroadcastServer.ListenerAccess.Lan, "policy: LAN listener allows LAN /cover");

        // LAN listener rejects Tailnet remote, Tailnet host, wrong port, other subnets, loopback, public
        Check(Eval(lanIp, tsPeer, lanIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: LAN listener rejects Tailnet remote IP");
        Check(Eval(lanIp, lanPeer, tsIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: LAN listener rejects Tailscale Host header");
        Check(Eval(lanIp, lanPeer, lanIp.ToString(), port + 1, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: LAN listener rejects mismatched Host port");
        Check(Eval(lanIp, IPAddress.Parse("192.168.4.42"), lanIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: LAN listener rejects foreign LAN subnet");
        Check(Eval(lanIp, IPAddress.Loopback, lanIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: LAN listener rejects loopback remote");
        Check(Eval(lanIp, IPAddress.Parse("8.8.8.8"), lanIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: LAN listener rejects public remote");

        // Tailnet listener allows Tailnet remote + exact Tailscale IP host for /, /stream, /cover
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Tailnet, "policy: Tailnet listener allows Tailnet peer + exact IP on /");
        Check(Eval(IPAddress.Parse("::ffff:100.85.12.34"), IPAddress.Parse("::ffff:100.64.0.9"), tsIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Tailnet, "policy: Tailnet listener unwraps IPv4-mapped local/remote for /stream");
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port, "/cover/rev1", sampleTailnet) == BroadcastServer.ListenerAccess.Tailnet, "policy: Tailnet listener allows Tailnet /cover");

        // Tailnet browser routes must be exact and cannot cross listeners.
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port, "/signal", sampleTailnet) == BroadcastServer.ListenerAccess.Tailnet, "policy: Tailnet listener allows /signal");
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port, "/SIGNAL", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects /SIGNAL");
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port, "/signal/sub", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects /signal/*");
        Check(Eval(tsIp, lanPeer, tsIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects LAN remote IP");
        Check(Eval(tsIp, IPAddress.Loopback, tsIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects loopback remote IP");
        Check(Eval(tsIp, IPAddress.Parse("8.8.8.8"), tsIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects public remote IP");
        Check(Eval(tsIp, IPAddress.Parse("100.63.255.255"), tsIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects 100.63.255.255 remote");
        Check(Eval(tsIp, tsPeer, lanIp.ToString(), port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects LAN IP Host");
        Check(Eval(tsIp, tsPeer, lanHost, port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects .local mDNS Host");
        Check(Eval(tsIp, tsPeer, "host.tailnet.ts.net", port, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects MagicDNS/arbitrary Host");
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), null, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects missing Host port");
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port + 1, "/stream", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: Tailnet listener rejects mismatched Host port");
        Check(Eval(tsIp, tsPeer, tsIp.ToString(), port, "/stream", null) == BroadcastServer.ListenerAccess.Denied, "policy: disabled Tailnet rejects requests targeting Tailscale local IP");
        Check(Eval(IPAddress.Loopback, tsPeer, tsIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: unmatched localIp is denied");
        Check(Eval(null, tsPeer, tsIp.ToString(), port, "/", sampleTailnet) == BroadcastServer.ListenerAccess.Denied, "policy: null localIp is denied");

        var notice = JsonSerializer.SerializeToUtf8Bytes(new { v = "dormcast/1", id = "dormcast-12345678", port = 8080, name = "一起听", ip = "8.8.8.8" });
        var vpn = TailnetDiscovery.Parse(notice, tsPeer)!;
        Check(vpn.IsTailnet && vpn.IpAddress.Equals(tsPeer) && vpn.FriendlyName == "一起听", "Discovery pins the UDP source");
        Check(TailnetDiscovery.Parse(notice, lanPeer) == null && TailnetDiscovery.Parse(new byte[1201], tsPeer) == null &&
            TailnetDiscovery.Parse("{}"u8, tsPeer) == null, "Discovery rejects LAN, oversized and malformed notices");
        var local = vpn with { IpAddress = lanPeer };
        Check(LanHostDiscovery.Merge([local], [vpn]).Single() == local && LanHostDiscovery.Merge([], [vpn]).Single() == vpn,
            "LAN takes precedence and falls back to the same live Tailnet room");
        const string fixture = """{"Self":{"TailscaleIPs":["100.70.0.1"]},"Peer":{"a":{"Online":true,"TailscaleIPs":["100.70.0.2","8.8.8.8"]},"b":{"Online":false,"TailscaleIPs":["100.70.0.3"]}}}""";
        Check(TailnetDiscovery.Peers(fixture, IPAddress.Parse("100.70.0.1")).Single().ToString() == "100.70.0.2" &&
              TailnetDiscovery.Peers(fixture, lanPeer).Length == 0, "Only locally visible online Tailnet peers on matching interface");

        // 8. Live dual-listener integration tests
        var lan = LanInterface.Discover().FirstOrDefault();
        if (lan == null)
        {
            Console.WriteLine("SKIP live Tailnet listener checks (no active LAN NIC)");
            return;
        }

        // Unavailable explicit Tailnet NIC fails fast cleanly
        await using (var failHost = new BroadcastHost())
        {
            try
            {
                await failHost.StartAsync(new BroadcastOptions(Port: 18088, TailnetEnabled: true), lan, null,
                    new TailnetInterface("missing-tailscale-id", "Tailscale", IPAddress.Parse("100.64.250.250")));
                throw new Exception("StartAsync accepted unavailable Tailnet interface");
            }
            catch (IOException)
            {
                Check(!failHost.Running && !failHost.TailnetActive, "BroadcastHost rejects unavailable Tailnet NIC without leaving host running");
            }
        }

        var tailnet = TailnetInterface.Discover();
        if (tailnet == null)
        {
            Console.WriteLine("SKIP live Tailnet listener checks (no active Tailscale 100.64.0.0/10 NIC)");
            return;
        }
        Check(tailnet.IsAvailable() && TailnetInterface.IsTailnet(tailnet.Address),
            $"discovered live Tailscale interface {tailnet}");

        if (File.Exists(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe")))
        {
            var visible = await TailnetDiscovery.OnlineAsync(tailnet.Address, CancellationToken.None);
            Check(visible.All(ip => TailnetInterface.IsTailnet(ip) && !ip.Equals(tailnet.Address)),
                $"Tailscale CLI listed {visible.Length} remote online IPv4 peers (no packets sent)");
        }
        using (var search = new LanHostDiscovery())
        {
            search.Start();
            using var sender = new UdpClient(new IPEndPoint(tailnet.Address, 0));
            for (var i = 0; i < 15 && !search.Hosts.Any(h => h.IsTailnet); i++)
            {
                await sender.SendAsync(notice, new IPEndPoint(tailnet.Address, TailnetDiscovery.Port));
                await Task.Delay(200);
            }
            Check(search.Hosts.Any(h => h.IsTailnet && h.FriendlyName == "一起听"), "Live UDP notice on Tailscale IPv4");
            await Task.Delay(TailnetDiscovery.LifetimeMs + 5000);
            Check(!search.Hosts.Any(h => h.IsTailnet && h.FriendlyName == "一起听"), "Unrefreshed Tailnet notice expires automatically");
        }

        // 8g. With TailnetEnabled = false (default), Tailscale IP is NOT bound
        const int offPort = 18088;
        await using (var lanOnlyHost = new BroadcastHost())
        {
            await lanOnlyHost.StartAsync(new BroadcastOptions(Port: offPort), lan);
            Check(!lanOnlyHost.TailnetActive && lanOnlyHost.TailnetJoinUrl == null && lanOnlyHost.TailnetAddress == null,
                "default TailnetEnabled=false leaves TailnetActive false and URLs null");
            using var diagDoc = JsonDocument.Parse(lanOnlyHost.Diagnostics());
            Check(!diagDoc.RootElement.GetProperty("tailnetEnabled").GetBoolean()
                && !diagDoc.RootElement.GetProperty("tailnetActive").GetBoolean()
                && diagDoc.RootElement.GetProperty("tailnetEndpoint").ValueKind == JsonValueKind.Null,
                "Diagnostics reports tailnetEnabled=false, tailnetActive=false, tailnetEndpoint=null when disabled");

            using var probeTailnet = new TcpListener(tailnet.Address, offPort);
            probeTailnet.Start();
            probeTailnet.Stop();
            Check(true, "default TailnetEnabled=false does NOT bind Tailscale IP or wildcard");
            await lanOnlyHost.StopAsync();
        }

        // 8a-8f. Live dual-listener test (LAN + Tailscale on same port 18089)
        const int dualPort = 18089;
        var coverBytes = new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42, 0x24 };
        var mockCtrl = new MockTailnetControl("rev-tailnet-1", coverBytes);
        await using var host = new BroadcastHost { AnnounceTailnet = false };
        await host.StartAsync(new BroadcastOptions(Name: "Tailnet 测试房", Port: dualPort, TailnetEnabled: true), lan, mockCtrl, tailnet);

        var lanUri = new Uri(host.IpJoinUrl!);
        var mdnsHost = new Uri(host.JoinUrl!).Host;
        var tsUri = new Uri(host.TailnetJoinUrl!);
        var token = JoinIdentity.Persistent.TailnetToken!;
        Check(tsUri.Fragment.Length == 0, "Tailnet links carry no long-lived secret");
        var lanToken = lanUri.Fragment[6..];
        Check(lanToken.Length == 64 && lanToken != token, "LAN and Tailnet credentials are distinct");

        Check(host.TailnetActive
            && host.TailnetAddress == tailnet.Address.ToString()
            && host.LanAvailable && host.TailnetAvailable && host.NetworkAvailable
            && tsUri.Host == tailnet.Address.ToString() && tsUri.Port == dualPort && token.Length == 64,
            $"dual-listener host active on LAN {lan.Address}:{dualPort} and Tailnet {tailnet.Address}:{dualPort}");

        var diagText = host.Diagnostics();
        using (var diagDoc = JsonDocument.Parse(diagText))
        {
            Check(diagDoc.RootElement.GetProperty("tailnetEnabled").GetBoolean()
                && diagDoc.RootElement.GetProperty("tailnetActive").GetBoolean()
                && diagDoc.RootElement.GetProperty("tailnetEndpoint").GetString() == $"http://{tailnet.Address}:{dualPort}"
                && !diagText.Contains(token, StringComparison.OrdinalIgnoreCase),
                "Diagnostics exposes Tailnet status/endpoint without leaking join token");
        }

        using var http = new HttpClient(new HttpClientHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(6) };
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(25));

        // 8a. Both LAN / and Tailnet / return HTTP 200
        Check((await http.GetAsync($"http://{lan.Address}:{dualPort}/", deadline.Token)).StatusCode == HttpStatusCode.OK,
            "live LAN listener serves / with HTTP 200");
        Check((await http.GetStringAsync($"http://{tailnet.Address}:{dualPort}/", deadline.Token)).Contains("/app.js"),
            "live Tailnet listener serves browser player with HTTP 200");
        Check((await http.GetAsync($"http://{tailnet.Address}:{dualPort}/style.css", deadline.Token)).StatusCode == HttpStatusCode.OK,
            "live Tailnet listener serves browser assets");
        using (var paddedPort = new HttpRequestMessage(HttpMethod.Get, $"http://{tailnet.Address}:{dualPort}/"))
        {
            paddedPort.Headers.Host = $"{tailnet.Address}:0{dualPort}";
            Check((await http.SendAsync(paddedPort, deadline.Token)).StatusCode == HttpStatusCode.Forbidden,
                "live Tailnet listener requires an exact IP:port Host");
        }

        // 8b. LAN listener rejects Tailscale Host (403)
        using (var lanBadHost = new HttpRequestMessage(HttpMethod.Get, $"http://{lan.Address}:{dualPort}/"))
        {
            lanBadHost.Headers.Host = $"{tailnet.Address}:{dualPort}";
            Check((await http.SendAsync(lanBadHost, deadline.Token)).StatusCode == HttpStatusCode.Forbidden,
                "live LAN listener rejects Tailscale Host header with 403");
        }

        // 8c. Tailnet listener rejects LAN Host, .local mDNS Host, arbitrary Host, and cross-origin WebSocket
        using (var tsLanHost = new HttpRequestMessage(HttpMethod.Get, $"http://{tailnet.Address}:{dualPort}/"))
        {
            tsLanHost.Headers.Host = $"{lan.Address}:{dualPort}";
            Check((await http.SendAsync(tsLanHost, deadline.Token)).StatusCode == HttpStatusCode.Forbidden,
                "live Tailnet listener rejects LAN Host header with 403");
        }
        using (var tsMdnsHost = new HttpRequestMessage(HttpMethod.Get, $"http://{tailnet.Address}:{dualPort}/"))
        {
            tsMdnsHost.Headers.Host = $"{mdnsHost}:{dualPort}";
            Check((await http.SendAsync(tsMdnsHost, deadline.Token)).StatusCode == HttpStatusCode.Forbidden,
                "live Tailnet listener rejects .local mDNS Host header with 403");
        }
        using (var tsEvilHost = new HttpRequestMessage(HttpMethod.Get, $"http://{tailnet.Address}:{dualPort}/"))
        {
            tsEvilHost.Headers.Host = $"attacker.example:{dualPort}";
            Check((await http.SendAsync(tsEvilHost, deadline.Token)).StatusCode == HttpStatusCode.Forbidden,
                "live Tailnet listener rejects arbitrary Host header with 403");
        }
        Check((await http.GetAsync($"http://{tailnet.Address}:{dualPort}/signal", deadline.Token)).StatusCode == HttpStatusCode.BadRequest,
            "live Tailnet listener rejects non-WebSocket /signal");
        string artworkKey;
        using (var browser = new ClientWebSocket())
        {
            browser.Options.Proxy = null;
            browser.Options.SetRequestHeader("Origin", $"http://{tailnet.Address}:{dualPort}");
            await browser.ConnectAsync(new Uri($"ws://{tailnet.Address}:{dualPort}/signal"), deadline.Token);
            await browser.SendAsync("""{"type":"hello","token":"","name":"web"}"""u8.ToArray(), WebSocketMessageType.Text, true, deadline.Token);
            var bytes = new byte[65536];
            var welcome = await browser.ReceiveAsync(bytes, deadline.Token);
            using var doc = JsonDocument.Parse(bytes.AsMemory(0, welcome.Count));
            artworkKey = doc.RootElement.GetProperty("coverToken").GetString()!;
            Check(doc.RootElement.GetProperty("type").GetString() == "welcome" && artworkKey.Length == 64 && artworkKey != token && artworkKey != lanToken,
                "Browser enters with no key and gets a broadcast-only cover credential");
            await VerifyWebRtcAsync(browser, tailnet.Address, deadline.Token);
            await browser.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);
        }
        using (var wsSignal = new ClientWebSocket())
        {
            wsSignal.Options.Proxy = null;
            wsSignal.Options.CollectHttpResponseDetails = true;
            wsSignal.Options.SetRequestHeader("Origin", "http://evil.example");
            try
            {
                await wsSignal.ConnectAsync(new Uri($"ws://{tailnet.Address}:{dualPort}/signal"), deadline.Token);
                throw new Exception("Tailnet /signal WebSocket accepted");
            }
            catch (WebSocketException)
            {
                Check(wsSignal.HttpStatusCode == HttpStatusCode.Forbidden,
                    $"live Tailnet listener rejects cross-origin WebSocket /signal with 403 (status={(int)wsSignal.HttpStatusCode})");
            }
        }
        using (var wsBadOrigin = new ClientWebSocket())
        {
            wsBadOrigin.Options.Proxy = null;
            wsBadOrigin.Options.CollectHttpResponseDetails = true;
            wsBadOrigin.Options.SetRequestHeader("Origin", "http://evil.example");
            try
            {
                await wsBadOrigin.ConnectAsync(new Uri($"ws://{tailnet.Address}:{dualPort}/stream"), deadline.Token);
                throw new Exception("Tailnet /stream cross-origin WebSocket accepted");
            }
            catch (WebSocketException)
            {
                Check(wsBadOrigin.HttpStatusCode == HttpStatusCode.Forbidden,
                    $"live Tailnet /stream rejects mismatched Origin with 403 (status={(int)wsBadOrigin.HttpStatusCode})");
            }
        }

        // 8d. Tailnet /stream rejects missing and wrong 64-hex token with 1008 PolicyViolation
        async Task AssertTailnetRejectedAsync(object helloPayload, string label)
        {
            using var ws = new ClientWebSocket();
            ws.Options.Proxy = null;
            ws.Options.SetRequestHeader("Origin", $"http://{tailnet.Address}:{dualPort}");
            await ws.ConnectAsync(new Uri($"ws://{tailnet.Address}:{dualPort}/stream"), deadline.Token);
            await ws.SendAsync(JsonSerializer.SerializeToUtf8Bytes(helloPayload), WebSocketMessageType.Text, true, deadline.Token);
            var close = await ws.ReceiveAsync(new byte[1024], deadline.Token);
            Check(close.CloseStatus == WebSocketCloseStatus.PolicyViolation, label);
            if (ws.State is WebSocketState.Open or WebSocketState.CloseReceived)
                await ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);
        }

        await AssertTailnetRejectedAsync(new { type = "hello", token = lanToken, name = "局域网令牌" },
            "LAN credential");
        await AssertTailnetRejectedAsync(new { type = "hello", token = artworkKey, name = "封面令牌" },
            "live Tailnet /stream rejects artwork token as join credential");
        await AssertTailnetRejectedAsync(new { type = "hello", name = "缺失令牌" },
            "live Tailnet /stream rejects missing token with 1008 PolicyViolation");
        await AssertTailnetRejectedAsync(new { type = "hello", token = new string('0', 64), name = "错误令牌" },
            "live Tailnet /stream rejects wrong 64-hex token with 1008 PolicyViolation");

        // 8e. Tailnet /stream accepts valid 64-hex token, streams Opus, reports Tailnet state & transport, and /cover auth works
        using var tsWs = new ClientWebSocket();
        tsWs.Options.Proxy = null;
        tsWs.Options.SetRequestHeader("Origin", $"http://{tailnet.Address}:{dualPort}");
        await tsWs.ConnectAsync(new Uri($"ws://{tailnet.Address}:{dualPort}/stream"), deadline.Token);
        await tsWs.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", token, name = "Tailnet 原生接收端" }),
            WebSocketMessageType.Text, true, deadline.Token);

        var rxBuf = new byte[65536];
        var gotWelcome = false;
        var decodedFrames = 0;
        using var decoder = OpusCodecFactory.CreateDecoder(48000, 2);
        var pcmScratch = new float[1920 * 2];

        while (!(gotWelcome && decodedFrames >= 3))
        {
            var len = 0;
            ValueWebSocketReceiveResult r;
            do
            {
                r = await tsWs.ReceiveAsync(rxBuf.AsMemory(len), deadline.Token);
                len += r.Count;
            } while (!r.EndOfMessage);

            if (r.MessageType == WebSocketMessageType.Close)
                throw new Exception($"Tailnet /stream closed unexpectedly ({tsWs.CloseStatus})");

            if (r.MessageType == WebSocketMessageType.Binary)
            {
                Check(len > 8, "Tailnet /stream binary frame contains 8-byte header + Opus payload");
                var duration = BinaryPrimitives.ReadUInt32LittleEndian(rxBuf.AsSpan(4, 4));
                var decoded = decoder.Decode(rxBuf.AsSpan(8, len - 8), pcmScratch, 1920, false);
                Check(duration == 960 && decoded == 960, $"Tailnet /stream Opus frame decodes cleanly ({decoded} samples)");
                decodedFrames++;
            }
            else if (r.MessageType == WebSocketMessageType.Text)
            {
                using var doc = JsonDocument.Parse(rxBuf.AsMemory(0, len));
                if (doc.RootElement.GetProperty("type").GetString() == "welcome")
                {
                    Check(doc.RootElement.GetProperty("protocol").GetString() == "timeline-v1",
                        "Tailnet /stream completes welcome handshake");
                    Check(doc.RootElement.GetProperty("coverToken").GetString() == artworkKey, "Tailnet welcome uses ephemeral artwork credential");
                    gotWelcome = true;
                }
            }
        }

        // Also connect a zero-auth LAN /stream client concurrently to confirm LAN isolation & transport label
        using var lanWs = new ClientWebSocket();
        lanWs.Options.Proxy = null;
        await lanWs.ConnectAsync(new Uri($"ws://{lanUri.Authority}/stream"), deadline.Token);
        await lanWs.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new { type = "hello", token = "", name = "LAN 原生接收端" }),
            WebSocketMessageType.Text, true, deadline.Token);
        var lanWelcome = false;
        while (!lanWelcome)
        {
            var len = 0;
            ValueWebSocketReceiveResult r;
            do
            {
                r = await lanWs.ReceiveAsync(rxBuf.AsMemory(len), deadline.Token);
                len += r.Count;
            } while (!r.EndOfMessage);
            if (r.MessageType == WebSocketMessageType.Text)
            {
                using var doc = JsonDocument.Parse(rxBuf.AsMemory(0, len));
                if (doc.RootElement.GetProperty("type").GetString() == "welcome")
                {
                    Check(doc.RootElement.GetProperty("coverToken").GetString() == lanToken, "LAN welcome exposes only LAN cover credential");
                    lanWelcome = true;
                }
            }
        }

        await Task.Delay(80, deadline.Token);
        var clients = host.Clients.Select(c => JsonSerializer.SerializeToElement(c)).ToArray();
        Check(clients.Any(c =>
            c.GetProperty("state").GetString() == "Tailnet 时间轴"
            && c.GetProperty("transport").GetString() == "tailnet"),
            "host client snapshot reports Tailnet session as state='Tailnet 时间轴' and transport='tailnet'");
        Check(clients.Any(c =>
            c.GetProperty("state").GetString() == "原生时间轴"
            && c.GetProperty("transport").GetString() == "lan"),
            "host client snapshot preserves LAN session as state='原生时间轴' and transport='lan'");

        // /cover/{rev} on Tailnet requires Bearer token
        Check((await http.GetAsync($"http://{tailnet.Address}:{dualPort}/cover/rev-tailnet-1", deadline.Token)).StatusCode == HttpStatusCode.Unauthorized,
            "live Tailnet /cover/{rev} rejects unauthenticated request with 401");
        foreach (var (address, wrong) in new[] { (tailnet.Address, lanToken), (lan.Address, token) })
        {
            using var crossed = new HttpRequestMessage(HttpMethod.Get, $"http://{address}:{dualPort}/cover/rev-tailnet-1");
            crossed.Headers.Authorization = new AuthenticationHeaderValue("Bearer", wrong);
            Check((await http.SendAsync(crossed, deadline.Token)).StatusCode == HttpStatusCode.Unauthorized,
                "cover rejects the other listener's credential");
        }
        using (var coverWrong = new HttpRequestMessage(HttpMethod.Get, $"http://{tailnet.Address}:{dualPort}/cover/rev-tailnet-1"))
        {
            coverWrong.Headers.Authorization = new AuthenticationHeaderValue("Bearer", new string('0', 64));
            Check((await http.SendAsync(coverWrong, deadline.Token)).StatusCode == HttpStatusCode.Unauthorized,
                "live Tailnet /cover/{rev} rejects invalid Bearer token with 401");
        }
        using (var coverOk = new HttpRequestMessage(HttpMethod.Get, $"http://{tailnet.Address}:{dualPort}/cover/rev-tailnet-1"))
        {
            coverOk.Headers.Authorization = new AuthenticationHeaderValue("Bearer", artworkKey);
            using var resp = await http.SendAsync(coverOk, deadline.Token);
            var body = await resp.Content.ReadAsByteArrayAsync(deadline.Token);
            Check(resp.StatusCode == HttpStatusCode.OK && body.SequenceEqual(coverBytes),
                "live Tailnet /cover/{rev} accepts valid Bearer token and serves artwork");
        }

        await tsWs.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);
        await lanWs.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "done", deadline.Token);

        // NativeTimelineReceiver connects over Tailnet directly (bypassing local HTTP proxy) and fetches cover with Bearer auth
        var phys = AudioDevices.ResolvePhysicalOutput(null);
        if (phys != null)
        {
            var tsRoom = ReceiverRoomStore.ParseJoinUrl(host.TailnetJoinUrl!) ?? throw new Exception("Invalid Tailnet join URL");
            await using var rx = new NativeTimelineReceiver(tsRoom, phys.Id, 0, "Tailnet NativeTimelineReceiver check");
            rx.Start();
            var lockDeadline = DateTime.UtcNow.AddSeconds(5);
            while (!rx.Snapshot().Locked && DateTime.UtcNow < lockDeadline)
                await Task.Delay(50, deadline.Token);
            Check(rx.Snapshot().Connected && rx.Snapshot().Locked,
                $"NativeTimelineReceiver connects and locks over Tailnet ({rx.Snapshot().Detail})");
            var fetchedCover = await rx.FetchCoverAsync("rev-tailnet-1", deadline.Token);
            Check(fetchedCover != null && fetchedCover.SequenceEqual(coverBytes),
                "NativeTimelineReceiver.FetchCoverAsync authenticates and loads cover over Tailnet");
        }

        // 8f. StopAsync() releases BOTH LAN and Tailnet TCP sockets cleanly
        await host.StopAsync();
        Check(!host.Running && !host.TailnetActive, "StopAsync clears Running and TailnetActive");
        using (var rebindLan = new TcpListener(lan.Address, dualPort)) { rebindLan.Start(); rebindLan.Stop(); }
        using (var rebindTs = new TcpListener(tailnet.Address, dualPort)) { rebindTs.Start(); rebindTs.Stop(); }
        Check(true, "StopAsync cleanly releases both LAN and Tailnet TCP sockets");
    }

    sealed class MockTailnetControl(string coverRevision, byte[] coverBytes) : IHostController
    {
        public NowPlayingInfo NowPlaying => new("Tailnet Track", "Artist", "Album", "app", true, coverRevision, 12, 180, true, true, true, true, true, true, true, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        public HostControlState ControlState => new(true, new(true, 0.5f, false, "Mock Speaker"));
        public event Action? StateChanged { add { } remove { } }
        public void Start() { }
        public CoverImage? Cover(string revision) => revision == coverRevision ? new CoverImage(coverRevision, "image/png", coverBytes) : null;
        public Task<HostControlResult> ExecuteAsync(string action, float? level, float? delta, bool? muted, double? position = null, CancellationToken ct = default) =>
            Task.FromResult(new HostControlResult(true, action, "已执行", ControlState, NowPlaying));
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }
}

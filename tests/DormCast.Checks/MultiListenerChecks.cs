using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text.Json;
using Concentus;
using DormCast.Hosting;
using DormCast.Networking;
using Makaretu.Dns;

static class MultiListenerChecks
{
    static void Check(bool ok, string message)
    {
        if (!ok) throw new Exception(message);
        Console.WriteLine("PASS " + message);
    }

    public static async Task RunAsync()
    {
        var nic = LanInterface.Discover().First();
        await using var host = new BroadcastHost();
        await host.StartAsync(new BroadcastOptions(Port: 18102, RemoteControlEnabled: false), nic);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var ct = timeout.Token;
        var ip = new Uri(host.IpJoinUrl!);
        var alias = new Uri(host.JoinUrl!);
        var clients = new List<Listener>();
        try
        {
            async Task<Listener> Join(int index)
            {
                var authority = index % 2 == 0 ? ip.Authority : alias.Authority;
                var client = new Listener();
                try
                {
                    await client.JoinAsync(ip, authority, index % 2 == 0 ? "" : alias.Fragment[6..], ct);
                    return client;
                }
                catch { client.Dispose(); throw; }
            }

            async Task Verify(int count)
            {
                var frames = await Task.WhenAll(clients.Select(c => c.ReadLiveAsync(ct)));
                Check(host.ConnectedCount == count && clients.Select(c => c.Id).Distinct().Count() == count,
                    $"{count} distinct native sessions with the same Android model name");
                Check(host.SyncState?.MeasuredDevices == count, $"{count} independent sync reports");
                var common = frames[0].Keys.Where(ts => frames.All(set => set.ContainsKey(ts))).ToArray();
                Check(common.Length >= 15 && common.All(ts => frames.All(set => set[ts].SequenceEqual(frames[0][ts]))),
                    $"Decoded matching live Opus frames at {common.Length} shared timestamps across {count} session(s)");
            }

            clients.Add(await Join(0));
            await Verify(1);
            clients.Add(await Join(1));
            await Verify(2);
            var concurrent = new[] { Join(2), Join(3), Join(4) };
            try { await Task.WhenAll(concurrent); }
            finally { clients.AddRange(concurrent.Where(t => t.IsCompletedSuccessfully).Select(t => t.Result)); }
            await Verify(5);
            var lost = clients[1];
            clients.RemoveAt(1);
            lost.Dispose(); // abrupt Wi-Fi loss
            await Verify(4);
            clients.Add(await Join(1));
            await Verify(5);
            Check(clients[^1].Id != lost.Id, "reconnection obtains a fresh session without replacing the others");

            if (host.FixedAddressAvailable)
                await CheckDiscoveryAsync(nic, alias, ct);
            else
                Console.WriteLine("SKIP multicast checks: fixed address unavailable");
            await Verify(5);
        }
        finally
        {
            foreach (var client in clients) client.Dispose();
            await host.StopAsync();
        }
    }

    static async Task QueryFromEphemeralPortAsync(LanInterface nic, DomainName service, DomainName instance, ushort id, CancellationToken ct)
    {
        using var udp = new UdpClient(new IPEndPoint(nic.Address, 0));
        udp.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, nic.Address.GetAddressBytes());
        var query = new Message { Id = id };
        query.Questions.Add(new Question { Name = service, Type = DnsType.PTR, Class = DnsClass.IN });
        await udp.SendAsync(query.ToByteArray(), new IPEndPoint(IPAddress.Parse("224.0.0.251"), 5353), ct);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(1));
        while (true)
        {
            var packet = await udp.ReceiveAsync(timeout.Token);
            if (!packet.RemoteEndPoint.Address.Equals(nic.Address)) continue;
            var reply = new Message();
            reply.Read(packet.Buffer);
            if (!reply.QR || reply.Id != id || !reply.Answers.OfType<PTRRecord>().Any(r => r.DomainName == instance)) continue;
            Check(reply.Answers.Count == 1 && reply.AdditionalRecords.Count == 3 &&
                reply.Answers.Concat(reply.AdditionalRecords).All(r => r.TTL == TimeSpan.FromSeconds(10)),
                $"legacy client {id} receives a single short-lived copy of each room record");
            return;
        }
    }

    static async Task CheckDiscoveryAsync(LanInterface nic, Uri alias, CancellationToken ct)
    {
        // Query after both startup announcements, while the first listeners are still connected.
        using var mdns = new MulticastService(nics => nics.Where(n => n.Id == nic.Id))
            { UseIpv4 = true, UseIpv6 = false, IgnoreDuplicateMessages = false };
        mdns.Start();
        var service = new DomainName("_http._tcp.local");
        var instance = new DomainName($"{alias.Host.Split('.')[0]}-{alias.Port}._http._tcp.local");
        await Task.WhenAll(Enumerable.Range(1, 5).Select(id => QueryFromEphemeralPortAsync(nic, service, instance, (ushort)id, ct)));
        foreach (var type in new[] { DnsType.PTR, DnsType.SRV, DnsType.TXT, DnsType.A })
        {
            var name = type == DnsType.PTR ? service : type == DnsType.A ? new DomainName(alias.Host) : instance;
            foreach (var qu in new[] { false, false, true, true })
            {
                var reply = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                void OnAnswer(object? sender, MessageEventArgs e)
                {
                    var records = e.Message.Answers.Concat(e.Message.AdditionalRecords).ToArray();
                    if (!e.Message.Answers.Any(r => r.Name == name && r.Type == type) ||
                        !records.All(r => r.TTL == TimeSpan.FromSeconds(120))) return;
                    if (type == DnsType.PTR && !records.OfType<PTRRecord>().Any(r => r.DomainName == instance)) return;
                    if (type is DnsType.PTR or DnsType.SRV &&
                        !records.OfType<SRVRecord>().Any(r => r.Name == instance && r.Port == alias.Port && r.Target.ToString() == alias.Host)) return;
                    if (type != DnsType.A && !records.OfType<TXTRecord>().Any(r => r.Name == instance)) return;
                    if (type != DnsType.TXT && !records.OfType<ARecord>().Any(r => r.Name.ToString() == alias.Host && r.Address.Equals(nic.Address))) return;
                    reply.TrySetResult();
                }
                mdns.AnswerReceived += OnAnswer;
                try
                {
                    if (qu) mdns.SendUnicastQuery(name, type: type);
                    else mdns.SendQuery(name, type: type);
                    var done = await Task.WhenAny(reply.Task, Task.Delay(400, ct));
                    Check(done == reply.Task, $"late listener receives {type} ({(qu ? "QU" : "QM")})");
                }
                finally { mdns.AnswerReceived -= OnAnswer; }
                await Task.Delay(35, ct);
            }
        }

        using var discovery = new LanHostDiscovery();
        var poll = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var since = Environment.TickCount64;
        mdns.QueryReceived += (_, e) =>
        {
            if (Environment.TickCount64 - since >= 3500 && e.RemoteEndPoint.Address.Equals(nic.Address)
                && e.Message.Questions.Any(q => q.Name == service && q.Type == DnsType.PTR))
                poll.TrySetResult();
        };
        for (var i = 0; i < 3; i++)
        {
            if (i == 0) discovery.Start();
            else discovery.Refresh();
            bool Found() => discovery.Hosts.Any(h => h.Port == alias.Port && h.IpAddress.Equals(nic.Address)
                && h.HostName == alias.Host && h.FriendlyName == "宿舍之音");
            for (var attempt = 0; attempt < 20 && !Found(); attempt++) await Task.Delay(20, ct);
            Check(Found(), $"native discovery round {i + 1} resolves the same room");
        }
        var blinked = false;
        discovery.Changed += hosts => { if (!hosts.Any(h => h.Port == alias.Port)) blinked = true; };
        await poll.Task.WaitAsync(TimeSpan.FromSeconds(7), ct);
        Check(!blinked && discovery.Hosts.Any(h => h.Port == alias.Port),
            "Visible discovery auto-queries after four seconds without clearing live rooms");
    }

    sealed class Listener : IDisposable
    {
        readonly ClientWebSocket socket = new();
        readonly IOpusDecoder decoder = OpusCodecFactory.CreateDecoder(48000, 2);
        readonly float[] pcm = new float[1920 * 2];
        readonly byte[] buffer = new byte[65536];
        uint? previous;
        int probe;
        public string? Id { get; private set; }

        ValueTask Send(object value, CancellationToken ct) =>
            socket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(value).AsMemory(), WebSocketMessageType.Text, true, ct);

        public async Task JoinAsync(Uri ip, string authority, string token, CancellationToken ct)
        {
            socket.Options.Proxy = null;
            socket.Options.SetRequestHeader("Host", authority);
            socket.Options.SetRequestHeader("Origin", "http://" + authority);
            await socket.ConnectAsync(new Uri($"ws://{ip.Authority}/stream"), ct);
            await Send(new { type = "hello", token, name = "Android 原生客户端 (same model)" }, ct);
            var (kind, length) = await Receive(ct);
            if (kind != WebSocketMessageType.Text) throw new Exception("Audio preceded welcome");
            using var doc = JsonDocument.Parse(buffer.AsMemory(0, length));
            var welcome = doc.RootElement;
            if (welcome.GetProperty("type").GetString() != "welcome" || welcome.GetProperty("protocol").GetString() != "timeline-v1")
                throw new Exception("Expected timeline welcome");
            Id = welcome.GetProperty("id").GetString() ?? throw new Exception("Missing session id");
        }

        async Task<(WebSocketMessageType, int)> Receive(CancellationToken ct)
        {
            var size = 0;
            ValueWebSocketReceiveResult result;
            do
            {
                result = await socket.ReceiveAsync(buffer.AsMemory(size), ct);
                if (result.MessageType == WebSocketMessageType.Close) throw new Exception("Unexpected stream close");
                size += result.Count;
            } while (!result.EndOfMessage);
            return (result.MessageType, size);
        }

        public async Task<Dictionary<uint, byte[]>> ReadLiveAsync(CancellationToken ct)
        {
            await Send(new { type = "sync-report", data = new { playing = true, naturalMs = 105, uncertaintyMs = 2,
                compensationOwner = "native-timeline-android" } }, ct);
            await Send(new { type = "ping", clientMs = ++probe }, ct);
            var frames = new Dictionary<uint, byte[]>();
            var fresh = false;
            while (frames.Count < 25)
            {
                var (type, size) = await Receive(ct);
                if (type == WebSocketMessageType.Text)
                {
                    using var doc = JsonDocument.Parse(buffer.AsMemory(0, size));
                    var message = doc.RootElement;
                    if (message.GetProperty("type").GetString() == "pong" && message.GetProperty("clientMs").GetDouble() == probe)
                        fresh = true;
                    continue;
                }
                var ts = BinaryPrimitives.ReadUInt32LittleEndian(buffer);
                if (previous is uint last && unchecked((int)(ts - last)) <= 0) throw new Exception("Timeline moved backwards");
                previous = ts;
                if (size <= 8 || BinaryPrimitives.ReadUInt32LittleEndian(buffer.AsSpan(4)) != 960 ||
                    decoder.Decode(buffer.AsSpan(8, size - 8), pcm, 1920, false) != 960)
                    throw new Exception("Invalid 20ms Opus frame");
                if (fresh) frames.Add(ts, buffer[..size]);
            }
            return frames;
        }

        public void Dispose() { socket.Dispose(); decoder.Dispose(); }
    }
}

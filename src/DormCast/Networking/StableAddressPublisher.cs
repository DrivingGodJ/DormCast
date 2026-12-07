using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using DormCast.Hosting;
using Makaretu.Dns;

namespace DormCast.Networking;

public sealed class StableAddressPublisher : IDisposable
{
    static readonly TimeSpan RecordTtl = TimeSpan.FromSeconds(120);
    static readonly TimeSpan ProbeBudget = TimeSpan.FromMilliseconds(1500);
    static readonly TimeSpan FollowUpAnnounceDelay = TimeSpan.FromMilliseconds(400);
    static readonly DomainName ServiceType = new("_http._tcp.local");
    static readonly DomainName ServicesEnumeration = new("_services._dns-sd._udp.local");

    readonly object _gate = new();
    MulticastService? _multicast;
    ServiceDiscovery? _discovery;
    ServiceProfile? _profile;
    CancellationTokenSource? _disposeCts;
    LanInterface? _nic;
    DomainName? _canonicalHost;
    string _canonicalHostText = "";
    volatile bool _answeredHostQuery;
    bool _disposed;

    public bool IsAvailable { get; private set; }
    public string Status { get; private set; } = "尚未发布固定地址";

    public void Start(LanInterface nic, JoinIdentity identity, int port, string? roomName = null)
        => StartAndVerifyAsync(nic, identity, port, roomName).GetAwaiter().GetResult();

    public async Task<bool> StartAndVerifyAsync(LanInterface nic, JoinIdentity identity, int port, string? roomName = null, CancellationToken ct = default)
    {
        StopInternal();
        IsAvailable = false;
        _answeredHostQuery = false;

        if (!HasActiveMulticastInterface(nic))
        {
            Status = "固定地址不可用，已切换 IPv4";
            AppLog.Write($"mDNS fixed address unavailable: NIC '{nic.Name}' ({nic.Address}) is not up or does not support multicast.");
            return false;
        }

        var canonicalHostText = identity.HostName.Trim().TrimEnd('.');
        var canonicalHost = new DomainName(canonicalHostText);
        var instanceLabel = canonicalHostText.Split('.')[0] + $"-{port}";
        var multicastLoopbackSeen = false;
        EventHandler<MessageEventArgs>? probeHandler = null;
        MulticastService? multicast = null;
        CancellationTokenSource? disposeCts = null;

        try
        {
            var profile = BuildProfile(instanceLabel, canonicalHost, port, nic.Address, roomName);
            multicast = new MulticastService(interfaces =>
                interfaces.Where(n => n.Id == nic.Id && n.OperationalStatus == OperationalStatus.Up && n.SupportsMulticast))
            {
                UseIpv4 = true,
                UseIpv6 = false,
                IgnoreDuplicateMessages = false
            };
            var discovery = new ServiceDiscovery(multicast);
            disposeCts = new CancellationTokenSource();

            lock (_gate)
            {
                if (_disposed)
                {
                    discovery.Dispose();
                    multicast.Dispose();
                    disposeCts.Dispose();
                    return false;
                }
                _nic = nic;
                _canonicalHost = canonicalHost;
                _canonicalHostText = canonicalHostText;
                _profile = profile;
                _multicast = multicast;
                _discovery = discovery;
                _disposeCts = disposeCts;
            }

            probeHandler = (_, e) =>
            {
                try
                {
                    foreach (var record in e.Message.Answers.Concat(e.Message.AdditionalRecords))
                    {
                        if (record is ARecord a &&
                            a.TTL > TimeSpan.Zero &&
                            a.Address.Equals(nic.Address) &&
                            a.Name.ToString().TrimEnd('.').Equals(canonicalHostText, StringComparison.OrdinalIgnoreCase))
                        {
                            Volatile.Write(ref multicastLoopbackSeen, true);
                            break;
                        }
                    }
                }
                catch { }
            };

            multicast.AnswerReceived += probeHandler;
            multicast.QueryReceived += OnQueryReceived;
            multicast.NetworkInterfaceDiscovered += OnNetworkInterfaceDiscovered;

            multicast.Start();
            discovery.Advertise(profile);
            SendAnnouncement();
            TrySendProbeQuery(multicast, canonicalHost);

            var followUpToken = disposeCts.Token;
            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(FollowUpAnnounceDelay, followUpToken).ConfigureAwait(false);
                    SendAnnouncement();
                }
                catch (OperationCanceledException) { }
                catch (Exception ex) { AppLog.Write("mDNS follow-up announce", ex); }
            }, CancellationToken.None);

            var verified = await VerifyResolutionAsync(
                multicast,
                canonicalHost,
                canonicalHostText,
                nic.Address,
                () => Volatile.Read(ref multicastLoopbackSeen) || _answeredHostQuery,
                disposeCts.Token,
                ct).ConfigureAwait(false);

            if (verified)
            {
                IsAvailable = true;
                Status = "固定地址已就绪";
                return true;
            }

            IsAvailable = false;
            Status = "固定地址不可用，已切换 IPv4";
            var multicastBound = Volatile.Read(ref multicastLoopbackSeen) || _answeredHostQuery;
            AppLog.Write($"mDNS fixed address verification failed for {canonicalHostText} -> {nic.Address} (multicastLoopback={multicastBound}).");
            if (!multicastBound)
                StopInternal();
            return false;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            IsAvailable = false;
            Status = "固定地址不可用，已切换 IPv4";
            StopInternal();
            throw;
        }
        catch (Exception ex)
        {
            IsAvailable = false;
            Status = "固定地址不可用，已切换 IPv4";
            AppLog.Write("mDNS fixed address unavailable", ex);
            StopInternal();
            return false;
        }
        finally
        {
            if (multicast != null && probeHandler != null)
            {
                try { multicast.AnswerReceived -= probeHandler; } catch { }
            }
        }
    }

    static bool HasActiveMulticastInterface(LanInterface nic)
    {
        try
        {
            foreach (var candidate in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (candidate.Id != nic.Id) continue;
                if (candidate.OperationalStatus != OperationalStatus.Up || !candidate.SupportsMulticast) return false;
                return candidate.GetIPProperties().UnicastAddresses.Any(u => u.Address.Equals(nic.Address));
            }
        }
        catch (Exception ex)
        {
            AppLog.Write("mDNS interface inspection failed", ex);
        }
        return false;
    }

    static ServiceProfile BuildProfile(string instanceLabel, DomainName canonicalHost, int port, IPAddress address, string? roomName)
    {
        var profile = new ServiceProfile(instanceLabel, "_http._tcp", (ushort)port, [address]);
        profile.HostName = canonicalHost;

        // Remove any auto-generated A/AAAA records (which may carry the OS hostname or IPv6 addresses)
        // and replace with a single canonical IPv4 A record for the chosen LAN interface.
        profile.Resources.RemoveAll(r => r is AddressRecord);
        profile.Resources.Add(new ARecord
        {
            Name = canonicalHost,
            Address = address,
            TTL = RecordTtl
        });

        foreach (var record in profile.Resources)
        {
            if (record is SRVRecord srv)
            {
                srv.Target = canonicalHost;
                srv.TTL = RecordTtl;
            }
            else if (record is TXTRecord txt)
            {
                txt.TTL = RecordTtl;
            }
        }

        AddAsciiSafeRoomName(profile, roomName);
        return profile;
    }

    static void AddAsciiSafeRoomName(ServiceProfile profile, string? roomName)
    {
        if (string.IsNullOrWhiteSpace(roomName)) return;
        var trimmed = roomName.Trim();
        // Makaretu.Dns.WireWriter.WriteString rejects non-ASCII characters (and >255-byte TXT strings).
        if (IsPrintableAscii(trimmed))
        {
            profile.AddProperty("name", trimmed.Length <= 240 ? trimmed : trimmed[..240]);
            return;
        }

        var encoded = EncodeUtf8Base64(trimmed, maxUtf8Bytes: 180);
        if (!string.IsNullOrEmpty(encoded))
            profile.AddProperty("name_b64", encoded);
    }

    static bool IsPrintableAscii(string value)
    {
        foreach (var ch in value)
            if (ch < 0x20 || ch > 0x7E) return false;
        return true;
    }

    static string EncodeUtf8Base64(string value, int maxUtf8Bytes)
    {
        var utf8 = Encoding.UTF8.GetBytes(value);
        if (utf8.Length <= maxUtf8Bytes) return Convert.ToBase64String(utf8);
        var cut = maxUtf8Bytes;
        while (cut > 0 && (utf8[cut] & 0xC0) == 0x80) cut--;
        return cut > 0 ? Convert.ToBase64String(utf8, 0, cut) : "";
    }

    void OnQueryReceived(object? sender, MessageEventArgs e)
    {
        MulticastService? multicast;
        ServiceProfile? profile;
        DomainName? canonicalHost;
        string canonicalHostText;
        IPAddress? address;
        lock (_gate)
        {
            if (_disposed || _multicast == null || _profile == null || _canonicalHost == null || _nic == null) return;
            multicast = _multicast;
            profile = _profile;
            canonicalHost = _canonicalHost;
            canonicalHostText = _canonicalHostText;
            address = _nic.Address;
        }

        try
        {
            var answerHostA = false;
            var answerServiceQu = false;

            foreach (var question in e.Message.Questions)
            {
                var rawClass = (ushort)question.Class;
                var maskedClass = (DnsClass)(rawClass & 0x7FFF);
                if (maskedClass is not (DnsClass.IN or DnsClass.ANY)) continue;

                var qName = question.Name.ToString().TrimEnd('.');
                if (qName.Equals(canonicalHostText, StringComparison.OrdinalIgnoreCase))
                {
                    // Answer A / ANY directly (including QU-bit 0x8001 queries that Makaretu's NameServer misses).
                    // Never emit wrong/stale addresses for AAAA queries.
                    if (question.Type is DnsType.A or DnsType.ANY)
                        answerHostA = true;
                }
                else if ((rawClass & 0x8000) != 0)
                {
                    // Makaretu.Dns.Resolving.NameServer does not mask the RFC 6762 QU bit (0x8000),
                    // so handle QU-flagged DNS-SD service discovery queries directly.
                    if ((qName.Equals(ServiceType.ToString(), StringComparison.OrdinalIgnoreCase) && question.Type is DnsType.PTR or DnsType.ANY) ||
                        (qName.Equals(ServicesEnumeration.ToString(), StringComparison.OrdinalIgnoreCase) && question.Type is DnsType.PTR or DnsType.ANY) ||
                        (qName.Equals(profile.FullyQualifiedName.ToString().TrimEnd('.'), StringComparison.OrdinalIgnoreCase) && question.Type is DnsType.SRV or DnsType.TXT or DnsType.ANY))
                    {
                        answerServiceQu = true;
                    }
                }
            }

            if (answerHostA)
            {
                var response = new Message { QR = true, AA = true };
                response.Answers.Add(new ARecord
                {
                    Name = canonicalHost,
                    Address = address,
                    TTL = RecordTtl
                });
                multicast.SendAnswer(response, e, checkDuplicate: false);
                _answeredHostQuery = true;
            }

            if (answerServiceQu)
            {
                var sdResponse = BuildAnnouncementMessage(profile, canonicalHost, address, RecordTtl);
                multicast.SendAnswer(sdResponse, e, checkDuplicate: false);
            }
        }
        catch (ObjectDisposedException) { }
        catch (Exception ex) { AppLog.Write("mDNS query answer failed", ex); }
    }

    void OnNetworkInterfaceDiscovered(object? sender, NetworkInterfaceEventArgs e)
    {
        try
        {
            string? targetId;
            lock (_gate) targetId = _nic?.Id;
            if (targetId != null && e.NetworkInterfaces.Any(n => n.Id == targetId))
                SendAnnouncement();
        }
        catch (Exception ex) { AppLog.Write("mDNS interface re-announce failed", ex); }
    }

    void SendAnnouncement()
    {
        MulticastService? multicast;
        ServiceProfile? profile;
        DomainName? canonicalHost;
        IPAddress? address;
        lock (_gate)
        {
            if (_disposed || _multicast == null || _profile == null || _canonicalHost == null || _nic == null) return;
            multicast = _multicast;
            profile = _profile;
            canonicalHost = _canonicalHost;
            address = _nic.Address;
        }

        try
        {
            var message = BuildAnnouncementMessage(profile, canonicalHost, address, RecordTtl);
            multicast.SendAnswer(message, checkDuplicate: false);
        }
        catch (ObjectDisposedException) { }
        catch (Exception ex) { AppLog.Write("mDNS announce failed", ex); }
    }

    static Message BuildAnnouncementMessage(ServiceProfile profile, DomainName canonicalHost, IPAddress address, TimeSpan ttl)
    {
        var message = new Message { QR = true, AA = true };
        message.Answers.Add(new PTRRecord
        {
            Name = profile.QualifiedServiceName,
            DomainName = profile.FullyQualifiedName,
            TTL = ttl
        });
        foreach (var resource in profile.Resources)
        {
            if (resource is ARecord)
                continue;
            message.Answers.Add(resource);
        }
        message.Answers.Add(new ARecord
        {
            Name = canonicalHost,
            Address = address,
            TTL = ttl
        });
        return message;
    }

    static void TrySendProbeQuery(MulticastService multicast, DomainName canonicalHost)
    {
        try { multicast.SendQuery(canonicalHost, DnsClass.IN, DnsType.A); }
        catch (Exception ex) { AppLog.Write("mDNS probe query failed", ex); }
    }

    async Task<bool> VerifyResolutionAsync(
        MulticastService multicast,
        DomainName canonicalHost,
        string canonicalHostText,
        IPAddress expectedAddress,
        Func<bool> multicastConfirmed,
        CancellationToken disposeToken,
        CancellationToken callerToken)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(disposeToken, callerToken);
        linked.CancelAfter(ProbeBudget);
        var deadline = Stopwatch.StartNew();

        for (var attempt = 0; attempt < 2; attempt++)
        {
            if (linked.IsCancellationRequested) break;
            var remainingMs = (int)(ProbeBudget.TotalMilliseconds - deadline.ElapsedMilliseconds);
            if (remainingMs <= 50) break;

            if (attempt > 0)
            {
                var pauseMs = Math.Min(300, Math.Max(50, remainingMs / 3));
                try { await Task.Delay(pauseMs, linked.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }

                SendAnnouncement();
                TrySendProbeQuery(multicast, canonicalHost);
                remainingMs = (int)(ProbeBudget.TotalMilliseconds - deadline.ElapsedMilliseconds);
                if (remainingMs <= 50) break;
            }

            var attemptTimeoutMs = attempt == 0 ? Math.Min(700, remainingMs) : remainingMs;
            using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(linked.Token);
            attemptCts.CancelAfter(attemptTimeoutMs);

            try
            {
                var resolved = await Dns.GetHostAddressesAsync(canonicalHostText, AddressFamily.InterNetwork, attemptCts.Token).ConfigureAwait(false);
                if (resolved.Any(ip => ip.Equals(expectedAddress)))
                {
                    // Give multicast loopback event a brief moment if OS answered from cache before our AnswerReceived callback ran.
                    if (!multicastConfirmed())
                    {
                        TrySendProbeQuery(multicast, canonicalHost);
                        try { await Task.Delay(60, linked.Token).ConfigureAwait(false); }
                        catch (OperationCanceledException) { }
                    }
                    if (multicastConfirmed())
                        return true;
                }
            }
            catch (OperationCanceledException) when (!callerToken.IsCancellationRequested && !disposeToken.IsCancellationRequested)
            {
                // Attempt timed out; continue to retry if budget remains.
            }
            catch (SocketException)
            {
                // OS mDNS resolution failed on this attempt; retry once after follow-up announce.
            }
        }

        return false;
    }

    void StopInternal()
    {
        MulticastService? multicast;
        ServiceDiscovery? discovery;
        ServiceProfile? profile;
        CancellationTokenSource? disposeCts;
        DomainName? canonicalHost;
        IPAddress? address;

        lock (_gate)
        {
            multicast = _multicast;
            discovery = _discovery;
            profile = _profile;
            disposeCts = _disposeCts;
            canonicalHost = _canonicalHost;
            address = _nic?.Address;

            _multicast = null;
            _discovery = null;
            _profile = null;
            _disposeCts = null;
            _canonicalHost = null;
            _canonicalHostText = "";
            _nic = null;
        }

        try { disposeCts?.Cancel(); } catch { }
        try { disposeCts?.Dispose(); } catch { }

        if (multicast != null)
        {
            try { multicast.QueryReceived -= OnQueryReceived; } catch { }
            try { multicast.NetworkInterfaceDiscovered -= OnNetworkInterfaceDiscovered; } catch { }

            if (canonicalHost != null && address != null)
            {
                try
                {
                    var goodbye = new Message { QR = true, AA = true };
                    goodbye.Answers.Add(new ARecord { Name = canonicalHost, Address = address, TTL = TimeSpan.Zero });
                    multicast.SendAnswer(goodbye, checkDuplicate: false);
                }
                catch { }
            }
        }

        try { if (profile != null) discovery?.Unadvertise(profile); }
        catch (Exception ex) { AppLog.Write("mDNS unadvertise", ex); }

        try { discovery?.Dispose(); } catch { }
        try { multicast?.Dispose(); } catch { }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
        }
        StopInternal();
    }
}

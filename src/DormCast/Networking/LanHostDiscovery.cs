using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Text;
using DormCast.Hosting;
using Makaretu.Dns;

namespace DormCast.Networking;

public sealed record DiscoveredLanHost(string ServiceName, string HostName, IPAddress IpAddress, int Port, string? DisplayName = null)
{
    public string Authority => $"{HostName}:{Port}";
    public string IpAuthority => $"{IpAddress}:{Port}";
    public string FriendlyName => string.IsNullOrWhiteSpace(DisplayName) ? ServiceName : DisplayName;
}

// Discovers DormCast hosts on the local subnet via mDNS (_http._tcp.local).
public sealed class LanHostDiscovery : IDisposable
{
    readonly ConcurrentDictionary<string, DiscoveredLanHost> _hosts = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, (string Target, ushort Port)> _srvs = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, IPAddress> _addrs = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, string> _names = new(StringComparer.OrdinalIgnoreCase);
    readonly object _gate = new();
    MulticastService? _multicast;
    ServiceDiscovery? _discovery;
    bool _disposed;

    public event Action<IReadOnlyList<DiscoveredLanHost>>? Changed;
    public IReadOnlyList<DiscoveredLanHost> Hosts => _hosts.Values.OrderBy(h => h.ServiceName, StringComparer.OrdinalIgnoreCase).ToArray();

    public void Start()
    {
        lock (_gate)
        {
            if (_disposed || _multicast != null) return;
            try
            {
                // Refresh clears our cache, so even a byte-identical reply is needed again.
                _multicast = new MulticastService { UseIpv6 = false, IgnoreDuplicateMessages = false };
                _discovery = new ServiceDiscovery(_multicast);
                _discovery.ServiceInstanceDiscovered += (_, e) => HandleInstanceDiscovered(e);
                _multicast.AnswerReceived += (_, e) => HandleAnswerReceived(e.Message);
                _multicast.Start();
                _discovery.QueryServiceInstances("_http._tcp");
            }
            catch (Exception ex)
            {
                AppLog.Write("LAN mDNS discovery start failed", ex);
                StopInternal();
            }
        }
    }

    public void Refresh()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _hosts.Clear();
            _srvs.Clear();
            _addrs.Clear();
            _names.Clear();
            if (_multicast == null) { Start(); return; }
            try { _discovery?.QueryServiceInstances("_http._tcp"); }
            catch (Exception ex) { AppLog.Write("LAN mDNS discovery refresh", ex); }
        }
        Changed?.Invoke(Hosts);
    }

    void HandleInstanceDiscovered(ServiceInstanceDiscoveryEventArgs e)
    {
        var fullName = e.ServiceInstanceName.ToString().TrimEnd('.');
        var instance = fullName.Split('.')[0];
        if (!instance.StartsWith("dormcast-", StringComparison.OrdinalIgnoreCase)) return;
        // AnswerReceived processes the records. Only request missing information:
        // a complete browse reply already contains the target, port and TXT data.
        var records = e.Message.Answers.Concat(e.Message.AdditionalRecords);
        try
        {
            if (!records.OfType<SRVRecord>().Any(r => r.Name == e.ServiceInstanceName))
                _multicast?.SendQuery(e.ServiceInstanceName, type: DnsType.SRV);
            if (!records.OfType<TXTRecord>().Any(r => r.Name == e.ServiceInstanceName))
                _multicast?.SendQuery(e.ServiceInstanceName, type: DnsType.TXT);
        }
        catch { }
    }

    void HandleAnswerReceived(Message message) => ProcessMessage(message);

    void ProcessMessage(Message message)
    {
        var dirty = false;
        foreach (var record in message.Answers.Concat(message.AdditionalRecords))
        {
            switch (record)
            {
                case SRVRecord srv:
                {
                    var key = srv.Name.ToString().TrimEnd('.');
                    var instance = key.Split('.')[0];
                    if (!instance.StartsWith("dormcast-", StringComparison.OrdinalIgnoreCase)) break;
                    if (srv.TTL == TimeSpan.Zero)
                    {
                        _srvs.TryRemove(instance, out _);
                        _names.TryRemove(instance, out _);
                        dirty |= _hosts.TryRemove(instance, out _);
                    }
                    else
                    {
                        var target = srv.Target.ToString().TrimEnd('.');
                        _srvs[instance] = (target, srv.Port);
                        dirty |= TryMaterialize(instance);
                        if (!_addrs.ContainsKey(target) && !message.Answers.Concat(message.AdditionalRecords)
                            .OfType<ARecord>().Any(r => r.Name == srv.Target))
                        {
                            try { _multicast?.SendQuery(srv.Target, type: DnsType.A); } catch { }
                        }
                    }
                    break;
                }
                case TXTRecord txt:
                {
                    var key = txt.Name.ToString().TrimEnd('.');
                    var instance = key.Split('.')[0];
                    if (!instance.StartsWith("dormcast-", StringComparison.OrdinalIgnoreCase)) break;
                    if (txt.TTL == TimeSpan.Zero)
                    {
                        if (_names.TryRemove(instance, out _)) dirty |= TryMaterialize(instance);
                    }
                    else
                    {
                        foreach (var entry in txt.Strings)
                        {
                            string? roomName = null;
                            if (entry.StartsWith("name_b64=", StringComparison.OrdinalIgnoreCase))
                            {
                                try { roomName = Encoding.UTF8.GetString(Convert.FromBase64String(entry[9..].Trim())).Trim(); }
                                catch (FormatException) { }
                            }
                            else if (entry.StartsWith("name=", StringComparison.OrdinalIgnoreCase))
                            {
                                roomName = entry[5..].Trim();
                            }
                            if (!string.IsNullOrEmpty(roomName))
                            {
                                _names[instance] = roomName;
                                dirty |= TryMaterialize(instance);
                                break;
                            }
                        }
                    }
                    break;
                }
                case AddressRecord addr when addr.Address.AddressFamily == AddressFamily.InterNetwork:
                {
                    var target = addr.Name.ToString().TrimEnd('.');
                    if (addr.TTL == TimeSpan.Zero) _addrs.TryRemove(target, out _);
                    else if (LanInterface.IsPrivate(addr.Address)) _addrs[target] = addr.Address;
                    foreach (var pair in _srvs.Where(p => p.Value.Target.Equals(target, StringComparison.OrdinalIgnoreCase)))
                        dirty |= TryMaterialize(pair.Key);
                    break;
                }
            }
        }
        if (dirty) Changed?.Invoke(Hosts);
    }

    bool TryMaterialize(string instance)
    {
        if (!_srvs.TryGetValue(instance, out var srv) || !_addrs.TryGetValue(srv.Target, out var ip)) return false;
        _names.TryGetValue(instance, out var displayName);
        var next = new DiscoveredLanHost(instance, srv.Target, ip, srv.Port, displayName);
        if (_hosts.TryGetValue(instance, out var existing) && existing == next) return false;
        _hosts[instance] = next;
        return true;
    }

    void StopInternal()
    {
        try { _discovery?.Dispose(); } catch { }
        try { _multicast?.Dispose(); } catch { }
        _discovery = null;
        _multicast = null;
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            StopInternal();
        }
    }
}

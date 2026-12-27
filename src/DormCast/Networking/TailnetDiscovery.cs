using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace DormCast.Networking;

// mDNS does not cross Tailscale. Hosts send small, keyless notices to online
// peers visible to the local daemon. Never enumerate an address range.
internal static class TailnetDiscovery
{
    internal const int Port = 41642;
    internal const int LifetimeMs = 11000;
    internal sealed record Notice(string v, string id, int port, string name);

    internal static DiscoveredLanHost? Parse(ReadOnlySpan<byte> data, IPAddress source)
    {
        if (data.Length is 0 or > 1200 || !TailnetInterface.IsTailnet(source)) return null;
        try
        {
            var n = JsonSerializer.Deserialize<Notice>(data);
            if (n is not { v: "dormcast/1", port: >= 1024 and <= 65535, name.Length: > 0 and <= 128 }
                || string.IsNullOrWhiteSpace(n.name) || n.name.Any(char.IsControl)
                || !Regex.IsMatch(n.id ?? "", @"\Adormcast-[a-f0-9]{8,24}\z")) return null;
            return new($"{n.id}-{n.port}", source.ToString(), source, n.port, n.name.Trim());
        }
        catch (JsonException) { return null; }
    }

    internal static IPAddress[] Peers(string json, IPAddress local)
    {
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        static IEnumerable<IPAddress> Ips(JsonElement node)
        {
            if (!node.TryGetProperty("TailscaleIPs", out var ips) || ips.ValueKind != JsonValueKind.Array) yield break;
            foreach (var item in ips.EnumerateArray())
                if (IPAddress.TryParse(item.GetString(), out var ip) && ip.AddressFamily == AddressFamily.InterNetwork
                    && TailnetInterface.IsTailnet(ip)) yield return ip;
        }
        if (!root.TryGetProperty("Self", out var self) || !Ips(self).Contains(local)
            || !root.TryGetProperty("Peer", out var peers) || peers.ValueKind != JsonValueKind.Object) return [];
        return peers.EnumerateObject().Select(p => p.Value)
            .Where(p => p.TryGetProperty("Online", out var online) && online.ValueKind == JsonValueKind.True)
            .SelectMany(Ips).Where(ip => !ip.Equals(local)).Distinct().ToArray();
    }

    internal static async Task<IPAddress[]> OnlineAsync(IPAddress local, CancellationToken ct)
    {
        var cli = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe");
        if (!File.Exists(cli)) return [];
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(4));
        using var process = Process.Start(new ProcessStartInfo(cli, "status --json")
        {
            UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true
        });
        if (process == null) return [];
        try
        {
            var json = await process.StandardOutput.ReadToEndAsync(timeout.Token);
            await process.WaitForExitAsync(timeout.Token);
            return process.ExitCode == 0 ? Peers(json, local) : [];
        }
        finally { if (!process.HasExited) process.Kill(); }
    }

    internal static async Task PublishAsync(TailnetInterface nic, string host, int port, string name, CancellationToken ct)
    {
        var data = JsonSerializer.SerializeToUtf8Bytes(new Notice("dormcast/1", host.Split('.')[0], port, name));
        IPAddress[] peers = [];
        long refreshAt = 0;
        while (!ct.IsCancellationRequested)
        {
            try
            {
                if (!nic.IsAvailable()) return;
                if (Environment.TickCount64 >= refreshAt)
                {
                    peers = [];
                    refreshAt = Environment.TickCount64 + 15000;
                    peers = await OnlineAsync(nic.Address, ct);
                }
                using var udp = new UdpClient(new IPEndPoint(nic.Address, 0));
                foreach (var peer in peers)
                {
                    try { await udp.SendAsync(data, new IPEndPoint(peer, Port), ct); }
                    catch (SocketException) { }
                }
            }
            catch (Exception ex) when (!ct.IsCancellationRequested) { Hosting.AppLog.Write("Tailnet discovery", ex); }
            catch (Exception) when (ct.IsCancellationRequested) { return; }
            try { await Task.Delay(3000, ct); } catch (OperationCanceledException) { return; }
        }
    }

    internal static async Task ListenAsync(Action<DiscoveredLanHost> received, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                if (TailnetInterface.Discover() is { } nic)
                {
                    using var udp = new UdpClient(new IPEndPoint(nic.Address, Port));
                    var nextCheck = Environment.TickCount64 + 3000;
                    while (!ct.IsCancellationRequested)
                    {
                        // Keep the socket bound while idle. Re-check the adapter at
                        // most once every 3 s, independently of packet frequency.
                        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        timeout.CancelAfter(3000);
                        try
                        {
                            var packet = await udp.ReceiveAsync(timeout.Token);
                            if (Parse(packet.Buffer, packet.RemoteEndPoint.Address) is { } host) received(host);
                        }
                        catch (OperationCanceledException) when (!ct.IsCancellationRequested) { }
                        if (Environment.TickCount64 < nextCheck) continue;
                        if (!nic.IsAvailable()) break;
                        nextCheck = Environment.TickCount64 + 3000;
                    }
                }
            }
            catch (OperationCanceledException) { continue; }
            catch (Exception ex) when (ex is SocketException or System.Net.NetworkInformation.NetworkInformationException) { }
            try { await Task.Delay(3000, ct); } catch (OperationCanceledException) { return; }
        }
    }
}

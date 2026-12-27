using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace DormCast.Networking;

public sealed record TailnetInterface(string Id, string Name, IPAddress Address)
{
    public override string ToString() => $"{Name}  ·  {Address}";

    public static bool IsTailnet(IPAddress? ip)
    {
        if (ip == null) return false;
        if (ip.IsIPv4MappedToIPv6) ip = ip.MapToIPv4();
        if (ip.AddressFamily != AddressFamily.InterNetwork) return false;
        var b = ip.GetAddressBytes();
        return b[0] == 100 && (b[1] & 0xC0) == 64;
    }

    public static bool IsTailscaleAdapter(string? name, string? description) =>
        Matches(name) || Matches(description);

    static bool Matches(string? label) => label != null && System.Text.RegularExpressions.Regex.IsMatch(
        label, @"^Tailscale(?:[0-9]+|[ -]Tunnel)?(?: #?[0-9]+)?$", System.Text.RegularExpressions.RegexOptions.IgnoreCase | System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    public static List<TailnetInterface> DiscoverAll() => NetworkInterface.GetAllNetworkInterfaces()
        .Where(n => n.OperationalStatus == OperationalStatus.Up
            && n.NetworkInterfaceType != NetworkInterfaceType.Loopback
            && IsTailscaleAdapter(n.Name, n.Description))
        .SelectMany(n => n.GetIPProperties().UnicastAddresses
            .Where(a => a.Address.AddressFamily == AddressFamily.InterNetwork && IsTailnet(a.Address))
            .Select(a => new TailnetInterface(n.Id, n.Name, a.Address)))
        .OrderBy(n => n.Name, StringComparer.Ordinal)
        .ThenBy(n => n.Address.ToString(), StringComparer.Ordinal)
        .ToList();

    public static TailnetInterface? Discover() => DiscoverAll() is [var single] ? single : null;

    public bool IsAvailable() => DiscoverAll().Any(n => n.Id == Id && n.Address.Equals(Address));
}

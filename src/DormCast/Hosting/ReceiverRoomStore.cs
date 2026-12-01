using System.Text.Json;
using System.Text.RegularExpressions;

namespace DormCast.Hosting;

public sealed record SavedReceiverRoom(string Id, string Name, string JoinUrl, string Host, int Port, string Token, long LastUsedAt)
{
    public static SavedReceiverRoom Direct(string name, string host, int port) =>
        new($"{host}:{port}".ToLowerInvariant(), string.IsNullOrWhiteSpace(name) ? host : name.Trim(), $"http://{host}:{port}", host, port, "", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
}

public static partial class ReceiverRoomStore
{
    [GeneratedRegex("^[a-fA-F0-9]{64}$")]
    private static partial Regex TokenRegex();

    [GeneratedRegex("^[a-zA-Z0-9._-]+:[0-9]{1,5}(?:/.*)?$")]
    private static partial Regex BareHostPortRegex();

    static string StorePath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DormCast", "receiver-rooms.json");

    public static SavedReceiverRoom Direct(string name, string host, int port) => SavedReceiverRoom.Direct(name, host, port);

    public static SavedReceiverRoom? ParseJoinUrl(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var input = raw.Trim();
        if (!input.Contains("://", StringComparison.Ordinal))
        {
            if (!BareHostPortRegex().IsMatch(input)) return null;
            input = "http://" + input;
        }
        if (!Uri.TryCreate(input, UriKind.Absolute, out var uri)) return null;
        if (!uri.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase) && !uri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)) return null;
        if (string.IsNullOrWhiteSpace(uri.Host)) return null;
        var port = uri.IsDefaultPort ? 80 : uri.Port;
        if (port is < 1024 or > 65535 && port != 80) return null;
        var fragment = uri.Fragment.TrimStart('#');
        if (string.IsNullOrEmpty(fragment))
            return Direct(uri.Host, uri.Host, port);
        string? token = null;
        foreach (var part in fragment.Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            var idx = part.IndexOf('=');
            if (idx > 0 && part[..idx] == "join") { token = part[(idx + 1)..]; break; }
        }
        if (string.IsNullOrEmpty(token) || !TokenRegex().IsMatch(token)) return null;
        var host = uri.Host;
        var normalizedToken = token.ToLowerInvariant();
        var cleanUrl = $"{uri.Scheme.ToLowerInvariant()}://{host}:{port}/#join={normalizedToken}";
        return new SavedReceiverRoom($"{host}:{port}".ToLowerInvariant(), host, cleanUrl, host, port, normalizedToken, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    }

    public static List<SavedReceiverRoom> Load()
    {
        try
        {
            if (!File.Exists(StorePath)) return [];
            var rooms = JsonSerializer.Deserialize<List<SavedReceiverRoom>>(File.ReadAllText(StorePath)) ?? [];
            return rooms.Where(r => !string.IsNullOrWhiteSpace(r.Id) && !string.IsNullOrWhiteSpace(r.Host) && TokenRegex().IsMatch(r.Token))
                .OrderByDescending(r => r.LastUsedAt)
                .ToList();
        }
        catch { return []; }
    }

    public static void Upsert(SavedReceiverRoom room)
    {
        var current = Load();
        var existingIdx = current.FindIndex(r => r.Id.Equals(room.Id, StringComparison.OrdinalIgnoreCase));
        var merged = room;
        if (existingIdx >= 0)
        {
            var old = current[existingIdx];
            current.RemoveAt(existingIdx);
            if (room.Name == room.Host && old.Name != old.Host)
                merged = room with { Name = old.Name };
        }
        current.Insert(0, merged);
        Save(current.Take(16).ToList());
    }

    public static void UpdateName(string roomId, string? title)
    {
        if (string.IsNullOrWhiteSpace(title)) return;
        var current = Load().Select(r => r.Id.Equals(roomId, StringComparison.OrdinalIgnoreCase) ? r with { Name = title.Trim() } : r).ToList();
        Save(current);
    }

    public static void Remove(string roomId)
    {
        var current = Load().Where(r => !r.Id.Equals(roomId, StringComparison.OrdinalIgnoreCase)).ToList();
        Save(current);
    }

    static void Save(List<SavedReceiverRoom> rooms)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(StorePath)!);
        var temp = StorePath + ".tmp";
        File.WriteAllText(temp, JsonSerializer.Serialize(rooms));
        File.Move(temp, StorePath, true);
    }
}

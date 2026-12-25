using System.Diagnostics;
using DormCast.Audio;

namespace DormCast.Hosting;

public sealed record HostVolumeState(bool Available, float Level, bool Muted, string? DeviceName);

public sealed record HostControlState(bool Enabled, HostVolumeState Volume);

public sealed record HostControlResult(bool Ok, string Action, string? Message = null, HostControlState? State = null, NowPlayingInfo? NowPlaying = null);

public interface IHostController : IAsyncDisposable
{
    NowPlayingInfo NowPlaying { get; }
    HostControlState ControlState { get; }
    CoverImage? Cover(string revision);
    event Action? StateChanged;
    void Start();
    Task<HostControlResult> ExecuteAsync(string action, float? level, float? delta, bool? muted, double? position = null, CancellationToken ct = default);
}

public sealed class HostControlService(BroadcastOptions options) : IHostController
{
    readonly NowPlayingService _music = new();
    readonly object _volumeGate = new();
    SpeakerVolumeController? _volume;
    long _lastTransportTicks;
    string? _lastTransportAction;
    long _lastVolumeProbeTicks;
    float _fallbackLevel = 0.5f;
    bool _fallbackMuted;
    string _fallbackDeviceName = "系统音量";
    float _desiredLevel;
    long _desiredLevelAt;
    bool _desiredMuted;
    long _desiredMutedAt;
    public event Action? StateChanged;
    public NowPlayingInfo NowPlaying => _music.Current;
    public HostControlState ControlState => new(options.RemoteControlEnabled, ReadVolume());
    public CoverImage? Cover(string revision) => _music.Cover(revision);
    public void Start()
    {
        _music.Changed += OnMusicChanged;
        _music.Start();
        if (options.RemoteControlEnabled)
        {
            _volume = new SpeakerVolumeController(options.OutputDeviceId);
            _volume.Changed += OnVolumeChanged;
        }
    }
    void OnMusicChanged(NowPlayingInfo _) => StateChanged?.Invoke();
    void OnVolumeChanged(SpeakerVolumeState state)
    {
        lock (_volumeGate)
        {
            _fallbackLevel = Math.Clamp(state.Level, 0f, 1f);
            _fallbackMuted = state.Muted;
            if (!string.IsNullOrWhiteSpace(state.Name)) _fallbackDeviceName = state.Name;
        }
        StateChanged?.Invoke();
    }
    SpeakerVolumeState? ResolveCurrentVolume()
    {
        var current = _volume?.Current;
        if (current != null)
        {
            lock (_volumeGate)
            {
                _fallbackLevel = Math.Clamp(current.Level, 0f, 1f);
                _fallbackMuted = current.Muted;
                if (!string.IsNullOrWhiteSpace(current.Name)) _fallbackDeviceName = current.Name;
            }
            return current;
        }
        var now = Stopwatch.GetTimestamp();
        var lastProbe = Interlocked.Read(ref _lastVolumeProbeTicks);
        if (lastProbe == 0 || Stopwatch.GetElapsedTime(lastProbe).TotalMilliseconds >= 2000)
        {
            Interlocked.Exchange(ref _lastVolumeProbeTicks, now);
            try
            {
                var probed = SpeakerVolume.Read(options.OutputDeviceId);
                if (probed != null)
                {
                    lock (_volumeGate)
                    {
                        _fallbackLevel = Math.Clamp(probed.Level, 0f, 1f);
                        _fallbackMuted = probed.Muted;
                        if (!string.IsNullOrWhiteSpace(probed.Name)) _fallbackDeviceName = probed.Name;
                    }
                    return probed;
                }
            }
            catch (Exception ex) { AppLog.Write("Fallback read speaker volume", ex); }
        }
        return null;
    }
    void ApplySpeakerVolume(float? level, bool? muted)
    {
        if (_volume != null)
        {
            if (level is { } reqLevel) _volume.RequestLevel(reqLevel);
            if (muted is { } reqMuted) _volume.RequestMute(reqMuted);
        }
        if (_volume == null || _volume.Current == null)
        {
            try
            {
                var probed = SpeakerVolume.Read(options.OutputDeviceId);
                if (probed != null)
                {
                    if (level is { } reqLevel) SpeakerVolume.Set(probed.DeviceId, reqLevel);
                    if (muted is { } reqMuted) SpeakerVolume.SetMute(probed.DeviceId, reqMuted);
                    lock (_volumeGate)
                    {
                        if (!string.IsNullOrWhiteSpace(probed.Name)) _fallbackDeviceName = probed.Name;
                    }
                }
            }
            catch (Exception ex) { AppLog.Write("Fallback write speaker volume", ex); }
        }
    }
    HostVolumeState ReadVolume()
    {
        if (!options.RemoteControlEnabled) return new(false, 0, false, null);
        var current = ResolveCurrentVolume();
        lock (_volumeGate)
        {
            var baseLevel = current?.Level ?? _fallbackLevel;
            var baseMuted = current?.Muted ?? _fallbackMuted;
            var name = current?.Name ?? _fallbackDeviceName;
            var level = _desiredLevelAt != 0 && Stopwatch.GetElapsedTime(_desiredLevelAt).TotalMilliseconds < 200 ? _desiredLevel : baseLevel;
            var muted = _desiredMutedAt != 0 && Stopwatch.GetElapsedTime(_desiredMutedAt).TotalMilliseconds < 200 ? _desiredMuted : baseMuted;
            return new(true, Math.Clamp(level, 0f, 1f), muted, name);
        }
    }
    public async Task<HostControlResult> ExecuteAsync(string action, float? level, float? delta, bool? muted, double? position = null, CancellationToken ct = default)
    {
        var normalized = (action ?? "").Trim().ToLowerInvariant();
        if (!options.RemoteControlEnabled)
            return new(false, normalized, "主机未开启浏览器远程控制", ControlState, NowPlaying);

        switch (normalized)
        {
            case "play":
            case "pause":
            case "toggle":
            case "previous":
            case "next":
            {
                var now = Stopwatch.GetTimestamp();
                var previousTicks = Interlocked.Read(ref _lastTransportTicks);
                if (previousTicks != 0 && _lastTransportAction == normalized && Stopwatch.GetElapsedTime(previousTicks).TotalMilliseconds < 120)
                    return new(true, normalized, null, ControlState, NowPlaying);
                Interlocked.Exchange(ref _lastTransportTicks, now);
                _lastTransportAction = normalized;
                var result = await _music.ControlAsync(normalized, ct).ConfigureAwait(false);
                var feedback = result.Message ?? (result.Ok ? normalized switch
                {
                    "play" => "主机已开始播放",
                    "pause" => "主机已暂停",
                    "toggle" => "已切换主机播放状态",
                    "previous" => "已切到上一首",
                    "next" => "已切到下一首",
                    _ => null
                } : null);
                return result with { Message = feedback, State = ControlState, NowPlaying = NowPlaying };
            }
            case "seek":
            {
                if (position is not { } sec || !double.IsFinite(sec) || sec < 0)
                    return new(false, normalized, "进度时间无效", ControlState, NowPlaying);
                var result = await _music.ControlAsync(normalized, sec, ct).ConfigureAwait(false);
                return result with { State = ControlState, NowPlaying = NowPlaying };
            }
            case "volume":
            {
                if (level is not { } raw || !float.IsFinite(raw) || raw < -0.001f || raw > 1.001f)
                    return new(false, normalized, "音量数值须在 0%–100% 之间", ControlState, NowPlaying);
                var current = ResolveCurrentVolume();
                var clamped = Math.Clamp(raw, 0f, 1f);
                bool nextMuted;
                string name;
                lock (_volumeGate)
                {
                    var currentMuted = current?.Muted ?? _fallbackMuted;
                    nextMuted = clamped > 0 ? false : currentMuted;
                    _fallbackLevel = clamped;
                    _fallbackMuted = nextMuted;
                    _desiredLevel = clamped; _desiredLevelAt = Stopwatch.GetTimestamp();
                    if (clamped > 0) { _desiredMuted = false; _desiredMutedAt = _desiredLevelAt; }
                    name = current?.Name ?? _fallbackDeviceName;
                }
                ApplySpeakerVolume(clamped, null);
                var nextState = new HostControlState(true, new HostVolumeState(true, clamped, nextMuted, name));
                return new(true, normalized, null, nextState, NowPlaying);
            }
            case "volume-step":
            {
                if (delta is not { } step || !float.IsFinite(step) || step is < -1f or > 1f)
                    return new(false, normalized, "音量步进数值无效", ControlState, NowPlaying);
                var current = ResolveCurrentVolume();
                float nextLevel;
                bool nextMuted;
                string name;
                lock (_volumeGate)
                {
                    var currentLevel = current?.Level ?? _fallbackLevel;
                    var currentMuted = current?.Muted ?? _fallbackMuted;
                    var baseLevel = _desiredLevelAt != 0 && Stopwatch.GetElapsedTime(_desiredLevelAt).TotalMilliseconds < 200 ? _desiredLevel : currentLevel;
                    nextLevel = Math.Clamp(MathF.Round((baseLevel + step) * 100f) / 100f, 0f, 1f);
                    nextMuted = nextLevel > 0 ? false : currentMuted;
                    _fallbackLevel = nextLevel;
                    _fallbackMuted = nextMuted;
                    _desiredLevel = nextLevel; _desiredLevelAt = Stopwatch.GetTimestamp();
                    if (nextLevel > 0) { _desiredMuted = false; _desiredMutedAt = _desiredLevelAt; }
                    name = current?.Name ?? _fallbackDeviceName;
                }
                ApplySpeakerVolume(nextLevel, null);
                var nextState = new HostControlState(true, new HostVolumeState(true, nextLevel, nextMuted, name));
                return new(true, normalized, null, nextState, NowPlaying);
            }
            case "mute":
            case "mute-toggle":
            {
                var current = ResolveCurrentVolume();
                bool nextMuted;
                float effectiveLevel;
                string name;
                lock (_volumeGate)
                {
                    var baseMuted = current?.Muted ?? _fallbackMuted;
                    var baseLevel = current?.Level ?? _fallbackLevel;
                    var currentMuted = _desiredMutedAt != 0 && Stopwatch.GetElapsedTime(_desiredMutedAt).TotalMilliseconds < 200 ? _desiredMuted : baseMuted;
                    nextMuted = normalized == "mute-toggle" ? !currentMuted : muted ?? !currentMuted;
                    effectiveLevel = _desiredLevelAt != 0 && Stopwatch.GetElapsedTime(_desiredLevelAt).TotalMilliseconds < 200 ? _desiredLevel : baseLevel;
                    _fallbackMuted = nextMuted;
                    _desiredMuted = nextMuted; _desiredMutedAt = Stopwatch.GetTimestamp();
                    name = current?.Name ?? _fallbackDeviceName;
                }
                ApplySpeakerVolume(null, nextMuted);
                var nextState = new HostControlState(true, new HostVolumeState(true, effectiveLevel, nextMuted, name));
                return new(true, normalized, nextMuted ? "主机已静音" : "主机已取消静音", nextState, NowPlaying);
            }
            default:
                return new(false, normalized, "不支持的控制指令", ControlState, NowPlaying);
        }
    }
    public async ValueTask DisposeAsync()
    {
        _music.Changed -= OnMusicChanged;
        if (_volume != null)
        {
            _volume.Changed -= OnVolumeChanged;
            _volume.Dispose();
            _volume = null;
        }
        await _music.DisposeAsync().ConfigureAwait(false);
    }
}

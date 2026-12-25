using System.Diagnostics;
using DormCast.Hosting;
using Microsoft.UI.Dispatching;
using Windows.Media;
using Windows.Media.Playback;
using Windows.Storage.Streams;

namespace DormCast.Desktop;

sealed class ReceiverMediaSession : IDisposable
{
    readonly DispatcherQueue _queue;
    readonly Action<SystemMediaTransportControlsButton> _onButton;
    readonly Action<double>? _onSeek;
    readonly object _gate = new();

    MediaPlayer? _player;
    SystemMediaTransportControls? _smtc;
    InMemoryRandomAccessStream? _thumbnailStream;
    bool _disposed;
    int _generation;

    string? _lastTitle;
    string? _lastArtist;
    string? _lastAlbum;
    string? _lastCoverRevision;
    bool _lastHasCover;
    MediaPlaybackStatus? _lastStatus;
    bool? _lastPreviousEnabled;
    bool? _lastNextEnabled;
    bool _lastTimelineAvailable;
    bool _timelineInitialized;
    double _lastTimelineDuration;
    double _lastTimelinePosition;
    bool _lastTimelinePlaying;
    long _lastTimelineSentTimestamp;

    public ReceiverMediaSession(
        DispatcherQueue queue,
        Action<SystemMediaTransportControlsButton> onButton,
        Action<double>? onSeek = null)
    {
        _queue = queue;
        _onButton = onButton;
        _onSeek = onSeek;
    }

    bool EnsureInitializedLocked()
    {
        if (_disposed) return false;
        if (_smtc != null) return true;
        try
        {
            var player = new MediaPlayer();
            player.CommandManager.IsEnabled = false;
            var smtc = player.SystemMediaTransportControls;
            smtc.IsEnabled = true;
            smtc.IsPlayEnabled = true;
            smtc.IsPauseEnabled = true;
            smtc.ButtonPressed += OnSmtcButtonPressed;
            smtc.PlaybackPositionChangeRequested += OnSmtcPlaybackPositionChangeRequested;
            _player = player;
            _smtc = smtc;
            return true;
        }
        catch (Exception ex)
        {
            AppLog.Write("SMTC initialize failed", ex);
            return false;
        }
    }

    void OnSmtcButtonPressed(SystemMediaTransportControls sender, SystemMediaTransportControlsButtonPressedEventArgs args)
    {
        var button = args.Button;
        _queue.TryEnqueue(() =>
        {
            if (!_disposed) _onButton(button);
        });
    }

    void OnSmtcPlaybackPositionChangeRequested(
        SystemMediaTransportControls sender,
        PlaybackPositionChangeRequestedEventArgs args)
    {
        var targetSeconds = args.RequestedPlaybackPosition.TotalSeconds;
        if (!double.IsFinite(targetSeconds) || targetSeconds < 0) return;
        _queue.TryEnqueue(() =>
        {
            if (!_disposed) _onSeek?.Invoke(targetSeconds);
        });
    }

    public void Update(
        string title,
        string artist,
        string album,
        bool playing,
        bool remoteActive,
        bool hasSession = false,
        bool canPrevious = false,
        bool canNext = false,
        bool positionAvailable = false,
        double positionSeconds = 0,
        double durationSeconds = 0)
    {
        var status = playing ? MediaPlaybackStatus.Playing : MediaPlaybackStatus.Paused;
        var prevEnabled = remoteActive && (!hasSession || canPrevious);
        var nextEnabled = remoteActive && (!hasSession || canNext);
        lock (_gate)
        {
            if (!EnsureInitializedLocked() || _smtc == null) return;
            try
            {
                var statusChanged = _lastStatus != status;
                if (statusChanged)
                {
                    _smtc.PlaybackStatus = status;
                    _lastStatus = status;
                }
                if (_lastPreviousEnabled != prevEnabled)
                {
                    _smtc.IsPreviousEnabled = prevEnabled;
                    _lastPreviousEnabled = prevEnabled;
                }
                if (_lastNextEnabled != nextEnabled)
                {
                    _smtc.IsNextEnabled = nextEnabled;
                    _lastNextEnabled = nextEnabled;
                }
                var trackChanged = _lastTitle != title || _lastArtist != artist || _lastAlbum != album;
                if (trackChanged)
                {
                    var updater = _smtc.DisplayUpdater;
                    updater.Type = MediaPlaybackType.Music;
                    updater.MusicProperties.Title = title;
                    updater.MusicProperties.Artist = artist;
                    updater.MusicProperties.AlbumTitle = album;
                    updater.Update();
                    _lastTitle = title;
                    _lastArtist = artist;
                    _lastAlbum = album;
                }

                UpdateTimelineLocked(positionAvailable, positionSeconds, durationSeconds, playing, trackChanged, statusChanged);
            }
            catch (Exception ex)
            {
                AppLog.Write("SMTC update failed", ex);
            }
        }
    }

    void UpdateTimelineLocked(
        bool positionAvailable,
        double positionSeconds,
        double durationSeconds,
        bool playing,
        bool trackChanged,
        bool statusChanged)
    {
        if (_smtc == null) return;
        var hasValidTimeline = positionAvailable && double.IsFinite(durationSeconds) && durationSeconds > 0;
        if (!hasValidTimeline)
        {
            if (!_timelineInitialized || _lastTimelineAvailable)
            {
                _smtc.UpdateTimelineProperties(new SystemMediaTransportControlsTimelineProperties
                {
                    StartTime = TimeSpan.Zero,
                    MinSeekTime = TimeSpan.Zero,
                    EndTime = TimeSpan.Zero,
                    MaxSeekTime = TimeSpan.Zero,
                    Position = TimeSpan.Zero
                });
                _timelineInitialized = true;
                _lastTimelineAvailable = false;
                _lastTimelineDuration = 0;
                _lastTimelinePosition = 0;
                _lastTimelinePlaying = false;
                _lastTimelineSentTimestamp = 0;
            }
            return;
        }

        var clampedPos = double.IsFinite(positionSeconds) ? Math.Clamp(positionSeconds, 0, durationSeconds) : 0;
        var elapsedSinceSend = _lastTimelineSentTimestamp > 0
            ? Stopwatch.GetElapsedTime(_lastTimelineSentTimestamp).TotalSeconds
            : double.PositiveInfinity;
        var expectedPos = _lastTimelineAvailable && _lastTimelineSentTimestamp > 0
            ? _lastTimelinePosition + (_lastTimelinePlaying ? elapsedSinceSend : 0)
            : clampedPos;
        var drift = Math.Abs(clampedPos - expectedPos);
        var durationChanged = Math.Abs(durationSeconds - _lastTimelineDuration) >= 0.5;
        var shouldUpdate = !_timelineInitialized
            || !_lastTimelineAvailable
            || trackChanged
            || statusChanged
            || durationChanged
            || drift >= 1.5
            || (playing && elapsedSinceSend >= 1.0)
            || (!playing && Math.Abs(clampedPos - _lastTimelinePosition) >= 0.5);

        if (!shouldUpdate) return;

        var endTime = TimeSpan.FromSeconds(durationSeconds);
        _smtc.UpdateTimelineProperties(new SystemMediaTransportControlsTimelineProperties
        {
            StartTime = TimeSpan.Zero,
            MinSeekTime = TimeSpan.Zero,
            EndTime = endTime,
            MaxSeekTime = endTime,
            Position = TimeSpan.FromSeconds(clampedPos)
        });
        _timelineInitialized = true;
        _lastTimelineAvailable = true;
        _lastTimelineDuration = durationSeconds;
        _lastTimelinePosition = clampedPos;
        _lastTimelinePlaying = playing;
        _lastTimelineSentTimestamp = Stopwatch.GetTimestamp();
    }

    public async Task UpdateThumbnailAsync(string? coverRevision, byte[]? bytes)
    {
        var hasCover = bytes is { Length: > 0 };
        int generation;
        lock (_gate)
        {
            if (_disposed) return;
            if (_lastCoverRevision == coverRevision && _lastHasCover == hasCover) return;
            if (!hasCover)
            {
                _lastCoverRevision = coverRevision;
                _lastHasCover = false;
                if (_smtc != null)
                {
                    try
                    {
                        var updater = _smtc.DisplayUpdater;
                        updater.Thumbnail = null;
                        updater.Update();
                    }
                    catch (Exception ex) { AppLog.Write("SMTC clear thumbnail failed", ex); }
                }
                _thumbnailStream?.Dispose();
                _thumbnailStream = null;
                return;
            }
            generation = _generation;
        }

        InMemoryRandomAccessStream? stream = null;
        try
        {
            stream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(stream.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(bytes!);
                await writer.StoreAsync();
                writer.DetachStream();
            }
            stream.Seek(0);
        }
        catch (Exception ex)
        {
            stream?.Dispose();
            AppLog.Write("SMTC prepare thumbnail failed", ex);
            return;
        }

        lock (_gate)
        {
            if (_disposed || _generation != generation || !EnsureInitializedLocked() || _smtc == null)
            {
                stream.Dispose();
                return;
            }
            try
            {
                var updater = _smtc.DisplayUpdater;
                if (updater.Type != MediaPlaybackType.Music)
                    updater.Type = MediaPlaybackType.Music;
                updater.Thumbnail = RandomAccessStreamReference.CreateFromStream(stream);
                updater.Update();
                var old = _thumbnailStream;
                _thumbnailStream = stream;
                stream = null;
                old?.Dispose();
                _lastCoverRevision = coverRevision;
                _lastHasCover = true;
            }
            catch (Exception ex)
            {
                stream?.Dispose();
                AppLog.Write("SMTC apply thumbnail failed", ex);
            }
        }
    }

    public void Clear()
    {
        lock (_gate)
        {
            _generation++;
            _lastTitle = null;
            _lastArtist = null;
            _lastAlbum = null;
            _lastCoverRevision = null;
            _lastHasCover = false;
            _lastStatus = null;
            _lastPreviousEnabled = null;
            _lastNextEnabled = null;
            _lastTimelineAvailable = false;
            _timelineInitialized = false;
            _lastTimelineDuration = 0;
            _lastTimelinePosition = 0;
            _lastTimelinePlaying = false;
            _lastTimelineSentTimestamp = 0;

            if (_smtc != null)
            {
                try
                {
                    _smtc.ButtonPressed -= OnSmtcButtonPressed;
                    _smtc.PlaybackPositionChangeRequested -= OnSmtcPlaybackPositionChangeRequested;
                    _smtc.UpdateTimelineProperties(new SystemMediaTransportControlsTimelineProperties
                    {
                        StartTime = TimeSpan.Zero,
                        MinSeekTime = TimeSpan.Zero,
                        EndTime = TimeSpan.Zero,
                        MaxSeekTime = TimeSpan.Zero,
                        Position = TimeSpan.Zero
                    });
                    _smtc.DisplayUpdater.ClearAll();
                    _smtc.DisplayUpdater.Update();
                    _smtc.PlaybackStatus = MediaPlaybackStatus.Closed;
                    _smtc.IsEnabled = false;
                }
                catch (Exception ex) { AppLog.Write("SMTC clear failed", ex); }
                _smtc = null;
            }
            try { _player?.Dispose(); }
            catch (Exception ex) { AppLog.Write("SMTC player dispose failed", ex); }
            _player = null;

            _thumbnailStream?.Dispose();
            _thumbnailStream = null;
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
        }
        Clear();
    }
}

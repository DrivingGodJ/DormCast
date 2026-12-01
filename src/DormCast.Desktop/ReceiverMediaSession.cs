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
    bool? _lastRemoteActive;

    public ReceiverMediaSession(DispatcherQueue queue, Action<SystemMediaTransportControlsButton> onButton)
    {
        _queue = queue;
        _onButton = onButton;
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

    public void Update(string title, string artist, string album, bool playing, bool remoteActive)
    {
        var status = playing ? MediaPlaybackStatus.Playing : MediaPlaybackStatus.Paused;
        lock (_gate)
        {
            if (!EnsureInitializedLocked() || _smtc == null) return;
            try
            {
                if (_lastStatus != status)
                {
                    _smtc.PlaybackStatus = status;
                    _lastStatus = status;
                }
                if (_lastRemoteActive != remoteActive)
                {
                    _smtc.IsNextEnabled = remoteActive;
                    _smtc.IsPreviousEnabled = remoteActive;
                    _lastRemoteActive = remoteActive;
                }
                if (_lastTitle != title || _lastArtist != artist || _lastAlbum != album)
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
            }
            catch (Exception ex)
            {
                AppLog.Write("SMTC update failed", ex);
            }
        }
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
            _lastRemoteActive = null;

            if (_smtc != null)
            {
                try
                {
                    _smtc.ButtonPressed -= OnSmtcButtonPressed;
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

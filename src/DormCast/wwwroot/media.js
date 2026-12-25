'use strict';
(() => {
  let info = {}, artworkUrl = null, revision = null, request = 0, station = '宿舍之音', playback = 'none';
  let seekHandler = null, seekable = false;
  const el = id => document.getElementById(id);
  const theme = () => window.DormCastTheme;
  const pick = (obj, pascal, camel) => (obj && obj[pascal] !== undefined ? obj[pascal] : obj?.[camel]);
  const fallbackIcon = () => {
    try { return new URL('/icon-512.png', location.origin).href; } catch { return '/icon-512.png'; }
  };
  function notifyAndroidMedia() {
    try {
      const title = pick(info, 'Title', 'title') || station;
      const artist = pick(info, 'Artist', 'artist') || '局域网实时广播';
      const album = pick(info, 'Album', 'album') || '';
      window.DormCastAndroid?.onMediaUpdate?.(title, artist, album, playback);
    } catch { /* Optional Android host bridge. */ }
  }
  function pushAndroidCover(img) {
    if (!window.DormCastAndroid?.onCoverUpdate) return;
    if (!img || !img.naturalWidth) {
      try { window.DormCastAndroid.onCoverUpdate(''); } catch {}
      return;
    }
    try {
      const size = 256;
      const canvas = document.createElement('canvas');
      canvas.width = size; canvas.height = size;
      const ctx = canvas.getContext('2d');
      if (!ctx) return;
      ctx.drawImage(img, 0, 0, size, size);
      window.DormCastAndroid.onCoverUpdate(canvas.toDataURL('image/jpeg', 0.82));
    } catch { /* Ignore cover bridge failure. */ }
  }
  function updatePositionState() {
    if (!('mediaSession' in navigator) || typeof navigator.mediaSession.setPositionState !== 'function') return;
    const positionAvailable = Boolean(pick(info, 'PositionAvailable', 'positionAvailable'));
    const duration = Number(pick(info, 'DurationSeconds', 'durationSeconds'));
    if (!positionAvailable || !Number.isFinite(duration) || duration <= 0) {
      try { navigator.mediaSession.setPositionState(); } catch {}
      return;
    }
    const rawPosition = Number(pick(info, 'PositionSeconds', 'positionSeconds'));
    let position = Number.isFinite(rawPosition) && rawPosition >= 0 ? rawPosition : 0;
    const hostPlaying = Boolean(pick(info, 'Playing', 'playing'));
    const updatedAt = Number(pick(info, 'PositionUpdatedAtUnixMs', 'positionUpdatedAtUnixMs'));
    if (hostPlaying && Number.isFinite(updatedAt) && updatedAt > 0) {
      position += Math.max(0, (Date.now() - updatedAt) / 1000);
    }
    position = Math.max(0, Math.min(duration, position));
    try {
      navigator.mediaSession.setPositionState({
        duration,
        playbackRate: 1,
        position
      });
    } catch { /* Optional position state in browsers. */ }
  }
  function syncSeekHandler() {
    if (!('mediaSession' in navigator)) return;
    try {
      navigator.mediaSession.setActionHandler('seekto', seekable && seekHandler
        ? details => {
            if (details && Number.isFinite(details.seekTime)) seekHandler(details.seekTime);
          }
        : null);
    } catch { /* Seek action handler may be unsupported. */ }
  }
  function metadata() {
    notifyAndroidMedia();
    if (!('mediaSession' in navigator) || !window.MediaMetadata) return;
    try {
      const artwork = artworkUrl
        ? [{ src: artworkUrl }]
        : [{ src: fallbackIcon(), sizes: '512x512', type: 'image/png' }];
      navigator.mediaSession.metadata = new MediaMetadata({
        title: pick(info, 'Title', 'title') || station,
        artist: pick(info, 'Artist', 'artist') || '局域网实时广播',
        album: pick(info, 'Album', 'album') || '',
        artwork
      });
      navigator.mediaSession.playbackState = playback;
    } catch { /* Media controls are optional in embedded browsers. */ }
    updatePositionState();
  }
  function clearCover(resetTheme = true) {
    el('artwork').hidden = true; el('artwork').removeAttribute('src');
    el('record').classList.remove('has-cover');
    if (artworkUrl) URL.revokeObjectURL(artworkUrl);
    artworkUrl = null;
    if (resetTheme) {
      theme()?.reset();
      pushAndroidCover(null);
    }
  }
  async function update(next, token, name) {
    info = next || {}; station = name || station;
    const title = pick(info, 'Title', 'title') || '';
    const artist = pick(info, 'Artist', 'artist') || '';
    const album = pick(info, 'Album', 'album') || '';
    const coverRevision = pick(info, 'CoverRevision', 'coverRevision') || '';
    const text = (id, value) => { if (el(id).textContent !== value) el(id).textContent = value; };
    text('song', title || '正在广播系统声音');
    text('artist', artist || (title ? 'Windows 媒体信息' : '播放器未提供歌曲信息'));
    text('album', album);
    metadata();
    const wanted = /^[a-f0-9]{16}$/.test(coverRevision) ? coverRevision : null;
    if (wanted === revision) return;
    revision = wanted; const current = ++request;
    clearCover(!wanted); metadata();
    if (!wanted) return;
    try {
      const response = await fetch(`/cover/${wanted}`, { headers: { Authorization: `Bearer ${token}` }, cache: 'no-store' });
      if (!response.ok) throw new Error('cover unavailable');
      const blob = await response.blob();
      if (current !== request) return;
      if (blob.size > 2 * 1024 * 1024 || !/^image\/(jpeg|png|webp|gif)$/.test(blob.type)) throw new Error('unsupported cover');
      const img = el('artwork');
      artworkUrl = URL.createObjectURL(blob); img.src = artworkUrl;
      img.hidden = false; el('record').classList.add('has-cover'); metadata();
    } catch {
      if (current === request) { revision = null; clearCover(true); metadata(); }
    }
  }
  function init(play, pause, onSeek = null) {
    seekHandler = typeof onSeek === 'function' ? onSeek : null;
    try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch {}
    if (!('mediaSession' in navigator)) return;
    for (const [action, handler] of [['play', play], ['pause', pause]]) {
      try { navigator.mediaSession.setActionHandler(action, handler); } catch {}
    }
    for (const action of ['seekbackward', 'seekforward', 'previoustrack', 'nexttrack']) {
      try { navigator.mediaSession.setActionHandler(action, null); } catch {}
    }
    syncSeekHandler();
  }
  function setSeekable(enabled) {
    const next = Boolean(enabled);
    if (next === seekable) return;
    seekable = next;
    syncSeekHandler();
  }
  function state(value) {
    playback = value;
    notifyAndroidMedia();
    if ('mediaSession' in navigator) { try { navigator.mediaSession.playbackState = value; } catch {} }
    updatePositionState();
  }
  function reset() {
    request++; revision = null; info = {}; seekable = false;
    clearCover(true); syncSeekHandler(); state('none'); metadata();
  }
  const artwork = el('artwork');
  artwork.addEventListener('load', () => {
    if (!artworkUrl || artwork.hidden || !artwork.naturalWidth) return;
    theme()?.applyFromImage(artwork);
    pushAndroidCover(artwork);
  });
  artwork.addEventListener('error', () => {
    if (!artworkUrl) return;
    clearCover(true); metadata();
  });
  window.DormCastMedia = { update, init, state, reset, setSeekable, updatePositionState };
})();

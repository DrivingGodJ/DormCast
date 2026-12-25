'use strict';
(() => {
  const el = id => document.getElementById(id);
  const tokenStorageKey = `DormCast.joinToken.${location.host}`;
  function readCookie(name) {
    const prefix = `${name}=`;
    for (const part of document.cookie.split(';')) {
      const trimmed = part.trim();
      if (trimmed.startsWith(prefix)) return decodeURIComponent(trimmed.slice(prefix.length));
    }
    return '';
  }
  function saveToken(value) {
    if (!value) return;
    try { localStorage.setItem(tokenStorageKey, value); } catch {}
    try { document.cookie = `DormCastJoin=${encodeURIComponent(value)}; path=/; max-age=31536000; samesite=strict`; } catch {}
  }
  function clearSavedToken() {
    try { localStorage.removeItem(tokenStorageKey); } catch {}
    try { document.cookie = 'DormCastJoin=; path=/; max-age=0; samesite=strict'; } catch {}
  }
  let token = new URLSearchParams(location.hash.slice(1)).get('join') || '';
  if (!token) { try { token = localStorage.getItem(tokenStorageKey) || ''; } catch {} }
  if (!token) token = readCookie('DormCastJoin');
  const clientName = window.DormCastAndroid ? 'Android 安卓客户端' : /iPhone|iPad/.test(navigator.userAgent) ? 'iPhone / iPad' : /Android/.test(navigator.userAgent) ? 'Android 浏览器' : /Macintosh/.test(navigator.userAgent) ? 'Mac 浏览器' : '电脑浏览器';
  const { SourceClock, sourceLatency, delayPlan, evaluateSyncGate } = window.DormCastSync;
  let ws, pc, audioContext, source, gain, fallback, stream, silentSink, delayNode, mediaOutput, mediaDestination;
  let generation = 0, retryTimer, statsTimer, pingTimer, syncTimer, progressTimer, fadeTimer = null, retries = 0, ended = false, paused = false;
  let previous = null, candidates = [], targetMs = 60, connected = false, hinted = false;
  let sourceClock = new SourceClock(), syncEnabled = true, commonTargetMs = 250, playoutTargetMs = 250, timelineStartMs = 40;
  let naturalWindow = [], naturalMs = null, syncReady = false, syncAlignedSince = null, syncWaitStartedAt = 0, ramp = null, plannedDelay = null, lastSyncReport = 0, lastPing = 0;
  let playbackStartedAt = 0, bufferEstimateMs = 60, fallbackTiming = false, referenceDevice = '等待测量';
  let localMonitorOnly = false;
  let syncDirection = 'stable', desiredTargetMs = 250;
  let displayError = null;
  let serverCompensation = false, senderDelayMs = 0, plannedSenderDelayMs = 0, hostCompensationReady = false, measuredAt = 0;
  let wsReady = false, remoteControl = { enabled: false, volume: { available: false, level: 0.5, muted: false, deviceName: null } };
  const emptyHostNowPlaying = () => ({
    Playing: false,
    HasSession: false,
    CanPlay: false,
    CanPause: false,
    CanPrevious: false,
    CanNext: false,
    CanSeek: false,
    PositionAvailable: false,
    PositionSeconds: 0,
    DurationSeconds: 0,
    PositionUpdatedAtUnixMs: 0,
    receivedAtMs: 0
  });
  let hostNowPlaying = emptyHostNowPlaying();
  let volumeDragging = false, lastVolumeInputAt = 0, pendingVolumeLevel = null, volumeTimer = null, feedbackTimer = null, feedbackActive = false;
  let seekDragging = false, seekGraceUntil = 0, lastSeekSentUnixMs = 0;
  let backgroundMode = Boolean(window.DormCastAndroid) || /Android|iPhone|iPad|iPod/.test(navigator.userAgent) || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1);
  try { const saved = localStorage.getItem('DormCast.backgroundMode'); if (saved !== null) backgroundMode = saved === 'true'; } catch {}
  el('backgroundMode').checked = backgroundMode;
  const media = window.DormCastMedia;
  let hardwareMs = 0;
  try { hardwareMs = Math.max(0, Math.min(1000, Number(localStorage.getItem('DormCast.hardwareOffsetMs')) || 0)); } catch {}
  el('hardwareOffset').value = hardwareMs;
  function useDirectBackgroundAudio() { return backgroundMode && serverCompensation; }
  function initIosPwaGuide() {
    const guide = el('iosPwaGuide');
    if (!guide) return;
    const isIos = /iPhone|iPad|iPod/.test(navigator.userAgent) || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1);
    const isStandalone = window.navigator.standalone === true || Boolean(window.matchMedia?.('(display-mode: standalone)').matches);
    let dismissed = false;
    try { dismissed = localStorage.getItem('DormCast.iosPwaDismissed') === 'true'; } catch {}
    if (isIos && !isStandalone && !window.DormCastAndroid && !dismissed) guide.hidden = false;
    el('iosPwaClose')?.addEventListener('click', () => { guide.hidden = true; });
    el('iosPwaDismiss')?.addEventListener('click', () => {
      guide.hidden = true;
      try { localStorage.setItem('DormCast.iosPwaDismissed', 'true'); } catch {}
    });
  }
  initIosPwaGuide();
  function cancelFadeIn() {
    if (fadeTimer) { clearInterval(fadeTimer); fadeTimer = null; }
  }
  function resetSyncLock() {
    cancelFadeIn();
    syncReady = false;
    syncAlignedSince = null;
    syncWaitStartedAt = 0;
    hostCompensationReady = false;
    displayError = null;
    naturalWindow = [];
    naturalMs = null;
  }
  function fadeInDirectAudio(audio) {
    cancelFadeIn();
    if (!audio) return;
    try { audio.volume = 0.05; } catch {}
    audio.muted = false;
    let step = 0;
    const steps = 8;
    fadeTimer = setInterval(() => {
      if (audio !== mediaOutput || paused || !syncReady) { cancelFadeIn(); return; }
      step++;
      try { audio.volume = step >= steps ? 1 : Math.min(1, 0.05 + 0.95 * (step / steps)); } catch {}
      if (step >= steps) cancelFadeIn();
    }, 20);
  }
  function addedDelaySeconds() {
    if (!ramp || !audioContext) return 0;
    const fraction = Math.max(0, Math.min(1, (audioContext.currentTime - ramp.at) / ramp.duration));
    return ramp.from + (ramp.to - ramp.from) * fraction;
  }
  function syncTick() {
    if (!syncEnabled) { el('syncStatus').textContent = '主机未启用统一同步'; return; }
    el('groupTarget').textContent = `${Math.round(commonTargetMs)} ms`;
    const directAudio = useDirectBackgroundAudio();
    if (!sourceClock.ready) {
      if (!syncReady && isPlaying()) el('syncStatus').textContent = '正在校时，对齐后出声…';
      return;
    }
    if (directAudio) { if (!isPlaying()) return; }
    else if (!audioContext || audioContext.state !== 'running') return;
    const receiver = pc?.getReceivers().find(r => r.track.kind === 'audio');
    const point = receiver?.getSynchronizationSources?.()[0];
    const outputMs = directAudio ? 0 : ((audioContext.baseLatency || 0) + (audioContext.outputLatency || 0)) * 1000;
    let measurement = sourceLatency(point, sourceClock, performance.now(), performance.timeOrigin, outputMs, timelineStartMs);
    fallbackTiming = measurement === null;
    if (fallbackTiming) {
      if (serverCompensation && document.hidden) { el('syncStatus').textContent = '后台持续补偿中'; return; }
      if (performance.now() - playbackStartedAt < 4000) { el('syncStatus').textContent = '等待时间戳，对齐后出声…'; return; }
      // Compatibility playback must remain audible even when a browser omits RTP playout timestamps.
      // Its buffer estimate never participates in choosing the slowest measured device.
      measurement = bufferEstimateMs + sourceClock.best.rtt / 2 + outputMs;
    }
    naturalWindow.push(measurement); if (naturalWindow.length > 3) naturalWindow.shift();
    if (!fallbackTiming) measuredAt = performance.now();
    const sorted = [...naturalWindow].sort((a, b) => a - b); naturalMs = sorted[Math.floor(sorted.length / 2)];
    const corrected = naturalMs + hardwareMs;
    const reportInterval = syncReady ? 500 : 250;
    if (performance.now() - lastSyncReport > reportInterval) {
      send({ type: 'sync-report', data: { naturalMs: corrected, uncertaintyMs: sourceClock.best.rtt / 2, playing: connected && isPlaying() && !fallbackTiming } });
      lastSyncReport = performance.now();
    }
    if (corrected - (serverCompensation ? senderDelayMs : 0) > 1940) {
      cancelFadeIn();
      if (directAudio && mediaOutput) mediaOutput.muted = true;
      else if (gain && audioContext) gain.gain.setTargetAtTime(0, audioContext.currentTime, 0.03);
      el('syncStatus').textContent = '超过 2 秒同步上限，请重连';
      return;
    }
    if (!directAudio && !delayNode) return;
    const direction = syncDirection === 'decreasing' ? `下调至 ${Math.round(desiredTargetMs)}ms · ` : syncDirection === 'settling' ? `稳定后下调至 ${Math.round(desiredTargetMs)}ms · ` : '';
    const detailText = () => serverCompensation
      ? `${direction}主机补偿 ${Math.round(senderDelayMs)}ms · 参考 ${referenceDevice}`
      : `${direction}基础 ${Math.round(naturalMs)}ms + 校准 ${hardwareMs}ms + 补偿 ${Math.round(addedDelaySeconds() * 1000)}ms · 参考 ${referenceDevice}`;
    if (!syncReady) {
      const current = directAudio ? 0 : addedDelaySeconds();
      const plan = directAudio || serverCompensation ? { seconds: 0, duration: 0.25 } : delayPlan(commonTargetMs, naturalMs, hardwareMs, current);
      const effectiveError = serverCompensation ? corrected - playoutTargetMs : corrected + plan.seconds * 1000 - playoutTargetMs;
      const now = performance.now();
      const gate = evaluateSyncGate({
        sampleCount: naturalWindow.length,
        fallbackTiming,
        serverCompensation,
        hostReady: hostCompensationReady,
        senderDelayMs,
        plannedSenderDelayMs,
        errorMs: effectiveError,
        alignedSinceMs: syncAlignedSince,
        nowMs: now,
        elapsedMs: syncWaitStartedAt ? now - syncWaitStartedAt : 0
      });
      syncAlignedSince = gate.alignedSinceMs;
      if (!gate.unlock) {
        const signed = `${effectiveError > 0 ? '+' : ''}${Math.round(effectiveError)}ms`;
        const waitHint = gate.reason === 'measuring'
          ? '正在测量延迟，对齐后出声…'
          : gate.reason === 'confirming'
            ? `即将对齐（偏差 ${signed}）…`
            : gate.reason === 'compensating'
              ? `主机补偿收敛中（偏差 ${signed}）…`
              : `等待同步对齐（偏差 ${signed}）…`;
        el('syncStatus').textContent = waitHint;
        el('syncDetail').textContent = detailText();
        if (connected && !paused) status('正在同步', waitHint, true);
        return;
      }
      if (directAudio) {
        syncReady = true;
        if (!paused && mediaOutput) fadeInDirectAudio(mediaOutput);
      } else {
        delayNode.delayTime.setValueAtTime(plan.seconds, audioContext.currentTime);
        ramp = { from: plan.seconds, to: plan.seconds, at: audioContext.currentTime, duration: 1 };
        plannedDelay = plan.seconds;
        syncReady = true;
        if (!paused) gain.gain.setTargetAtTime(1, audioContext.currentTime, 0.05);
      }
      const readyMsg = gate.reason === 'fallback'
        ? '已启用兼容播放'
        : gate.reason === 'timeout'
          ? '已开始播放，后台继续对齐'
          : '已同步收听';
      if (connected && !paused) status('正在收听', readyMsg, true);
    } else if (!directAudio) {
      const current = addedDelaySeconds(), plan = serverCompensation ? { seconds: 0, duration: 0.25 } : delayPlan(commonTargetMs, naturalMs, hardwareMs, current);
      if (Math.abs(plan.seconds - plannedDelay) > 0.008) {
        delayNode.delayTime.cancelScheduledValues(audioContext.currentTime);
        delayNode.delayTime.setValueAtTime(current, audioContext.currentTime);
        delayNode.delayTime.linearRampToValueAtTime(plan.seconds, audioContext.currentTime + plan.duration);
        ramp = { from: current, to: plan.seconds, at: audioContext.currentTime, duration: plan.duration }; plannedDelay = plan.seconds;
      }
    }
    const instantaneousError = corrected + (directAudio ? 0 : addedDelaySeconds() * 1000) - playoutTargetMs;
    displayError = displayError === null ? instantaneousError : displayError + (instantaneousError - displayError) * 0.25;
    const error = displayError;
    el('syncStatus').textContent = document.hidden && serverCompensation ? '后台持续补偿中' : fallbackTiming ? '兼容播放（无源时间戳）' : `${Math.abs(error) > 15 ? '平滑对齐中' : '已同步'} · 偏差 ${error > 0 ? '+' : ''}${Math.round(error)}ms`;
    el('syncDetail').textContent = detailText();
  }
  function status(text, message, live = false) {
    el('connection').textContent = text;
    if (message !== undefined) el('message').textContent = message;
    el('dot').classList.toggle('live', live);
    document.body.classList.toggle('playing', live && !paused && isPlaying());
    media.state(isPlaying() && live ? 'playing' : connected ? 'paused' : 'none');
  }
  function send(value) { if (ws?.readyState === WebSocket.OPEN) ws.send(JSON.stringify(value)); }
  function pickField(raw, pascal, camel) {
    if (!raw) return undefined;
    return raw[pascal] !== undefined ? raw[pascal] : raw[camel];
  }
  function formatTime(seconds) {
    if (!Number.isFinite(seconds) || seconds < 0) return '--:--';
    const total = Math.floor(seconds);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = total % 60;
    const mm = String(m).padStart(2, '0');
    const ss = String(s).padStart(2, '0');
    return h > 0 ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
  }
  function isRemoteActive() {
    return wsReady && !ended && remoteControl.enabled;
  }
  function canRemoteSeek() {
    return isRemoteActive() && hostNowPlaying.PositionAvailable && hostNowPlaying.CanSeek && hostNowPlaying.DurationSeconds > 0;
  }
  function getInterpolatedPositionSeconds() {
    if (!hostNowPlaying.PositionAvailable || hostNowPlaying.DurationSeconds <= 0) return null;
    let pos = hostNowPlaying.PositionSeconds;
    if (hostNowPlaying.Playing) {
      const elapsedSec = hostNowPlaying.PositionUpdatedAtUnixMs > 0
        ? Math.max(0, (Date.now() - hostNowPlaying.PositionUpdatedAtUnixMs) / 1000)
        : Math.max(0, (performance.now() - hostNowPlaying.receivedAtMs) / 1000);
      pos += elapsedSec;
    }
    return Math.max(0, Math.min(hostNowPlaying.DurationSeconds, pos));
  }
  function renderHostProgress() {
    const wrap = el('hostProgressWrap');
    const slider = el('hostSeek');
    const elapsedEl = el('hostElapsed');
    const durationEl = el('hostDuration');
    if (!wrap || !slider || !elapsedEl || !durationEl) return;

    const seekEnabled = canRemoteSeek();
    wrap.classList.toggle('is-disabled', !seekEnabled);
    slider.disabled = !seekEnabled;
    media.setSeekable?.(seekEnabled);

    const hasTimeline = wsReady && !ended && hostNowPlaying.PositionAvailable && hostNowPlaying.DurationSeconds > 0;
    if (!hasTimeline) {
      if (!seekDragging) {
        slider.value = '0';
        elapsedEl.textContent = '--:--';
      }
      durationEl.textContent = '--:--';
      slider.setAttribute('aria-valuetext', '不可用');
      return;
    }

    const duration = hostNowPlaying.DurationSeconds;
    durationEl.textContent = formatTime(duration);
    if (!seekDragging) {
      const pos = getInterpolatedPositionSeconds() ?? 0;
      const permille = Math.max(0, Math.min(1000, Math.round((pos / duration) * 1000)));
      slider.value = String(permille);
      const elapsedText = formatTime(pos);
      elapsedEl.textContent = elapsedText;
      slider.setAttribute('aria-valuetext', `${elapsedText} / ${formatTime(duration)}`);
    }
  }
  function commitHostSeek(targetSec) {
    if (!canRemoteSeek() || !Number.isFinite(targetSec)) return;
    const clamped = Math.max(0, Math.min(hostNowPlaying.DurationSeconds, targetSec));
    const nowUnix = Date.now();
    lastSeekSentUnixMs = nowUnix;
    seekGraceUntil = performance.now() + 900;
    hostNowPlaying.PositionSeconds = clamped;
    hostNowPlaying.PositionUpdatedAtUnixMs = nowUnix;
    hostNowPlaying.receivedAtMs = performance.now();
    renderHostProgress();
    sendHostControl({ action: 'seek', position: Number(clamped.toFixed(2)) });
  }
  function normalizeControl(raw) {
    if (!raw) return null;
    const v = raw.Volume ?? raw.volume ?? {};
    const rawLevel = Number(v.Level ?? v.level);
    return {
      enabled: (raw.Enabled ?? raw.enabled) === true,
      volume: {
        available: (v.Available ?? v.available) === true,
        level: Number.isFinite(rawLevel) ? Math.max(0, Math.min(1, rawLevel)) : 0.5,
        muted: (v.Muted ?? v.muted) === true,
        deviceName: v.DeviceName ?? v.deviceName ?? null
      }
    };
  }
  function defaultRemoteFeedback() {
    if (!wsReady || ended) return '连接后可控制播放与音量';
    if (!remoteControl.enabled) return '主机未开启远程控制';
    if (remoteControl.volume.deviceName) return `主机扬声器：${remoteControl.volume.deviceName}`;
    return '可控制播放、进度与音量';
  }
  function showRemoteFeedback(text, isError = false) {
    if (!text) return;
    clearTimeout(feedbackTimer);
    feedbackActive = true;
    const node = el('remoteFeedback');
    node.textContent = text;
    node.classList.toggle('error', isError);
    feedbackTimer = setTimeout(() => {
      feedbackActive = false;
      node.classList.remove('error');
      node.textContent = defaultRemoteFeedback();
    }, 2600);
  }
  function renderRemoteControl() {
    const active = isRemoteActive();
    const hasSession = Boolean(hostNowPlaying.HasSession);
    const playing = Boolean(hostNowPlaying.Playing);
    const canPrev = active && (!hasSession || hostNowPlaying.CanPrevious);
    const canNext = active && (!hasSession || hostNowPlaying.CanNext);
    const canPlayPause = active && (!hasSession || hostNowPlaying.CanPlay || hostNowPlaying.CanPause);
    const volActive = active;

    el('remoteControl').classList.toggle('is-disabled', !active);
    el('hostPrev').disabled = !canPrev;
    el('hostPlayPause').disabled = !canPlayPause;
    el('hostNext').disabled = !canNext;
    el('hostMute').disabled = !volActive;
    el('hostVolDown').disabled = !volActive;
    el('hostVolUp').disabled = !volActive;
    el('hostVolume').disabled = !volActive;

    const badge = el('hostPlaybackBadge');
    badge.classList.toggle('playing', active && playing);
    badge.textContent = !wsReady || ended ? '未连接' : !remoteControl.enabled ? '主机已关闭' : playing ? '主机播放中' : hasSession ? '主机已暂停' : '已连接';

    const showPauseIcon = hasSession && playing;
    el('hostPlayIcon').hidden = showPauseIcon;
    el('hostPauseIcon').hidden = !showPauseIcon;
    el('hostPlayLabel').textContent = !hasSession ? '播放 / 暂停' : playing ? '暂停主机' : '播放主机';
    el('hostPlayPause').classList.toggle('is-playing', active && showPauseIcon);
    el('hostPlayPause').setAttribute('aria-pressed', String(showPauseIcon));
    el('hostPlayPause').setAttribute('aria-label', !hasSession ? '切换主机播放或暂停' : playing ? '暂停主机播放' : '播放主机');

    if (volActive) {
      if (!volumeDragging && performance.now() - lastVolumeInputAt > 600) {
        const pct = Math.round(remoteControl.volume.level * 100);
        el('hostVolume').value = String(pct);
        el('hostVolumeValue').textContent = remoteControl.volume.muted ? '静音' : `${pct}%`;
        el('hostMute').classList.toggle('is-muted', remoteControl.volume.muted);
        el('hostVolIcon').hidden = remoteControl.volume.muted;
        el('hostMuteIcon').hidden = !remoteControl.volume.muted;
      }
    } else {
      el('hostVolumeValue').textContent = '—';
      el('hostMute').classList.remove('is-muted');
      el('hostVolIcon').hidden = false;
      el('hostMuteIcon').hidden = true;
    }
    renderHostProgress();
    if (!feedbackActive) {
      el('remoteFeedback').classList.remove('error');
      el('remoteFeedback').textContent = defaultRemoteFeedback();
    }
  }
  function applyHostState(nextPlaying, nextControl, fromSeekResult = false) {
    if (nextPlaying) {
      const rawCanPlay = pickField(nextPlaying, 'CanPlay', 'canPlay');
      const rawCanPause = pickField(nextPlaying, 'CanPause', 'canPause');
      const rawCanPrev = pickField(nextPlaying, 'CanPrevious', 'canPrevious');
      const rawCanNext = pickField(nextPlaying, 'CanNext', 'canNext');
      const rawDuration = Number(pickField(nextPlaying, 'DurationSeconds', 'durationSeconds'));
      const duration = Number.isFinite(rawDuration) && rawDuration > 0 ? rawDuration : 0;
      const rawPosition = Number(pickField(nextPlaying, 'PositionSeconds', 'positionSeconds'));
      let position = Number.isFinite(rawPosition) && rawPosition >= 0 ? rawPosition : 0;
      if (duration > 0) position = Math.min(duration, position);
      const positionAvailable = Boolean(pickField(nextPlaying, 'PositionAvailable', 'positionAvailable')) && duration > 0;
      const rawUpdatedAt = Number(pickField(nextPlaying, 'PositionUpdatedAtUnixMs', 'positionUpdatedAtUnixMs'));
      let updatedAt = Number.isFinite(rawUpdatedAt) && rawUpdatedAt > 0 ? rawUpdatedAt : 0;
      let receivedAtMs = performance.now();

      if (fromSeekResult) {
        seekGraceUntil = 0;
      } else if (
        performance.now() < seekGraceUntil &&
        positionAvailable &&
        Math.abs(duration - hostNowPlaying.DurationSeconds) < 0.5 &&
        updatedAt > 0 &&
        updatedAt < lastSeekSentUnixMs - 200
      ) {
        position = hostNowPlaying.PositionSeconds;
        updatedAt = hostNowPlaying.PositionUpdatedAtUnixMs;
        receivedAtMs = hostNowPlaying.receivedAtMs;
      }

      hostNowPlaying = {
        Playing: Boolean(pickField(nextPlaying, 'Playing', 'playing')),
        HasSession: Boolean(pickField(nextPlaying, 'HasSession', 'hasSession')),
        CanPlay: rawCanPlay === undefined ? true : Boolean(rawCanPlay),
        CanPause: rawCanPause === undefined ? true : Boolean(rawCanPause),
        CanPrevious: rawCanPrev === undefined ? true : Boolean(rawCanPrev),
        CanNext: rawCanNext === undefined ? true : Boolean(rawCanNext),
        CanSeek: Boolean(pickField(nextPlaying, 'CanSeek', 'canSeek')),
        PositionAvailable: positionAvailable,
        PositionSeconds: position,
        DurationSeconds: duration,
        PositionUpdatedAtUnixMs: updatedAt,
        receivedAtMs
      };
    }
    const normalized = normalizeControl(nextControl);
    if (normalized) remoteControl = normalized;
    renderRemoteControl();
  }
  function sendHostControl(payload) {
    if (!wsReady || ended || !remoteControl.enabled) return;
    send({ type: 'control', ...payload });
  }
  function flushVolume() {
    clearTimeout(volumeTimer); volumeTimer = null;
    if (pendingVolumeLevel === null) return;
    const level = pendingVolumeLevel;
    pendingVolumeLevel = null;
    sendHostControl({ action: 'volume', level });
  }
  function isPlaying() {
    if (paused) return false;
    if (useDirectBackgroundAudio()) return Boolean(mediaOutput && !mediaOutput.paused);
    return Boolean(audioContext ? audioContext.state === 'running' && silentSink && !silentSink.paused && (!mediaOutput || !mediaOutput.paused) : fallback && !fallback.paused);
  }
  function audioElement() {
    const audio = new Audio(); audio.setAttribute('playsinline', ''); audio.className = 'audio-output'; document.body.append(audio); return audio;
  }
  function interrupted() {
    if (!connected || paused || !playbackStartedAt || isPlaying()) return;
    send({ type: 'sync-report', data: { playing: false } });
    el('listen').textContent = '继续收听 ↗';
    status('播放已暂停', '返回后点「继续收听」恢复');
  }
  async function play() {
    if (localMonitorOnly) { status('主机预览', '主机由桌面端播放，网页不重复出声', connected); return; }
    if (!stream) { status('等待音频', '正在连接主机…'); return; }
    try {
      if (useDirectBackgroundAudio()) {
        // Bypass AudioContext entirely when host handles delay compensation, keeping native media playback alive in mobile background/lock-screen.
        if (!mediaOutput) {
          mediaOutput = audioElement();
          mediaOutput.srcObject = stream;
          mediaOutput.volume = 1;
          mediaOutput.addEventListener('pause', interrupted);
        }
        mediaOutput.muted = syncEnabled && !syncReady;
        await mediaOutput.play();
      } else {
        // Chromium needs a playing media element to pull remote WebRTC audio into Web Audio.
        // The original track remains silent; only the compensated graph is audible.
        if (!silentSink) {
          silentSink = audioElement(); silentSink.muted = true; silentSink.volume = 0;
          silentSink.autoplay = true; silentSink.srcObject = stream;
        }
        const sinkPlayback = silentSink.play();
        if (!audioContext && !fallback) {
          const AC = window.AudioContext || window.webkitAudioContext;
          if (AC) {
            audioContext = new AC({ latencyHint: 'interactive' });
            source = audioContext.createMediaStreamSource(stream);
            gain = audioContext.createGain();
            gain.gain.value = syncEnabled ? 0 : 1;
            delayNode = audioContext.createDelay(2); source.connect(delayNode); delayNode.connect(gain);
            if (backgroundMode) {
              mediaDestination = audioContext.createMediaStreamDestination(); gain.connect(mediaDestination);
              mediaOutput = audioElement(); mediaOutput.srcObject = mediaDestination.stream;
              mediaOutput.addEventListener('pause', interrupted);
            } else gain.connect(audioContext.destination);
            audioContext.addEventListener('statechange', interrupted);
          } else {
            fallback = audioElement(); fallback.srcObject = stream; fallback.addEventListener('pause', interrupted);
          }
        }
        if (audioContext) {
          if (audioContext.state !== 'running' && syncReady) {
            source.disconnect(); delayNode.disconnect(); delayNode = audioContext.createDelay(2);
            source.connect(delayNode); delayNode.connect(gain); gain.gain.value = 0;
            resetSyncLock(); ramp = null; plannedDelay = null;
          } else if (syncEnabled && !syncReady && gain) {
            gain.gain.setValueAtTime(0, audioContext.currentTime);
          }
          const resume = audioContext.resume(); await Promise.all([resume, sinkPlayback, mediaOutput?.play()]);
        } else { await sinkPlayback; await fallback.play(); }
      }
      paused = false;
      if (!playbackStartedAt) playbackStartedAt = performance.now();
      if (syncEnabled && !syncReady && !syncWaitStartedAt) syncWaitStartedAt = performance.now();
      if (useDirectBackgroundAudio()) {
        if (mediaOutput && (!syncEnabled || syncReady)) { mediaOutput.muted = false; mediaOutput.volume = 1; }
      } else if (gain && (!syncEnabled || syncReady)) {
        gain.gain.setTargetAtTime(1, audioContext.currentTime, 0.03);
      }
      if (!isPlaying()) throw new Error('autoplay');
      el('listen').textContent = '暂停收听';
      status(connected ? (syncEnabled && !syncReady ? '正在同步' : '正在收听') : '正在连接', syncEnabled && !syncReady ? '对齐后自动出声…' : '已同步收听', connected);
      send({ type: 'visibility', hidden: document.hidden });
    } catch {
      el('listen').textContent = '开始收听 ↗';
      status('等待收听', '点「开始收听」允许播放声音');
    }
  }
  function applyBuffer() {
    hinted = false;
    for (const receiver of pc?.getReceivers() || []) {
      if (receiver.track.kind !== 'audio') continue;
      try {
        if ('jitterBufferTarget' in receiver) { receiver.jitterBufferTarget = targetMs; hinted = true; }
      } catch { /* The browser may reject or ignore a target. */ }
    }
    const owner = serverCompensation ? '主机补偿' : '本机补偿';
    el('bufferSupport').textContent = hinted ? `抖动缓冲目标 ${targetMs}ms · ${owner}` : `默认抖动缓冲 · ${owner}`;
  }
  async function cleanup() {
    clearInterval(statsTimer); clearInterval(pingTimer); clearInterval(syncTimer); clearInterval(progressTimer);
    clearTimeout(volumeTimer); clearTimeout(feedbackTimer); volumeTimer = feedbackTimer = null;
    wsReady = false; volumeDragging = false; seekDragging = false; seekGraceUntil = 0; lastSeekSentUnixMs = 0;
    pendingVolumeLevel = null; feedbackActive = false;
    hostNowPlaying = emptyHostNowPlaying();
    remoteControl = { enabled: false, volume: { available: false, level: 0.5, muted: false, deviceName: null } };
    renderRemoteControl();
    const oldWs = ws, oldPc = pc, oldContext = audioContext, oldFallback = fallback, oldSink = silentSink, oldOutput = mediaOutput;
    ws = pc = audioContext = source = gain = fallback = stream = silentSink = delayNode = mediaOutput = mediaDestination = null;
    connected = false; previous = null; candidates = []; sourceClock = new SourceClock();
    resetSyncLock(); ramp = null; plannedDelay = null; lastSyncReport = 0;
    playbackStartedAt = 0; fallbackTiming = false; senderDelayMs = 0; plannedSenderDelayMs = 0; measuredAt = 0;
    if (oldWs) { oldWs.onclose = oldWs.onmessage = oldWs.onerror = null; oldWs.close(); }
    if (oldPc) { oldPc.onconnectionstatechange = oldPc.onicecandidate = oldPc.ontrack = null; oldPc.close(); }
    for (const audio of [oldFallback, oldSink, oldOutput]) if (audio) { audio.removeEventListener('pause', interrupted); audio.pause(); audio.srcObject = null; audio.remove(); }
    oldContext?.removeEventListener('statechange', interrupted);
    media.reset();
    if (oldContext) await oldContext.close().catch(() => {});
  }
  function reconnect(message) {
    if (ended || retryTimer) return;
    generation++;
    const delay = Math.min(1000 * 2 ** Math.min(retries++, 5), 15000);
    status('正在重连', message || '连接中断，正在重连…');
    void cleanup();
    retryTimer = setTimeout(() => { retryTimer = null; void connect(); }, delay);
  }
  async function stats() {
    const current = pc;
    if (!current || current.connectionState !== 'connected') return;
    try {
      const report = await current.getStats();
      if (current !== pc) return;
      let inbound, pair;
      report.forEach(r => {
        if (r.type === 'inbound-rtp' && (r.kind === 'audio' || r.mediaType === 'audio')) inbound = r;
        if (r.type === 'candidate-pair' && r.state === 'succeeded' && r.nominated) pair = r;
      });
      if (!inbound) return;
      const received = inbound.packetsReceived || 0, lost = inbound.packetsLost || 0;
      let loss = null, buffer = null;
      if (previous && received >= previous.received) {
        const dr = received - previous.received, dl = Math.max(0, lost - previous.lost);
        if (dr + dl > 0) loss = dl * 100 / (dr + dl);
        const emitted = (inbound.jitterBufferEmittedCount || 0) - previous.emitted;
        if (emitted > 0) buffer = ((inbound.jitterBufferDelay || 0) - previous.delay) * 1000 / emitted;
      }
      previous = { received, lost, emitted: inbound.jitterBufferEmittedCount || 0, delay: inbound.jitterBufferDelay || 0 };
      if (buffer !== null) bufferEstimateMs = buffer;
      const data = {
        rttMs: pair?.currentRoundTripTime !== undefined ? pair.currentRoundTripTime * 1000 : null,
        jitterMs: inbound.jitter !== undefined ? inbound.jitter * 1000 : null,
        bufferMs: buffer, lossPercent: loss, packetsReceived: received, packetsLost: lost,
        concealedSamples: inbound.concealedSamples ?? null, totalSamplesReceived: inbound.totalSamplesReceived ?? null,
        audioEnergy: inbound.totalAudioEnergy ?? null, targetMs, bufferHintSupported: hinted,
        outputLatencyMs: audioContext?.outputLatency !== undefined ? audioContext.outputLatency * 1000 : null, browserBaseLatencyMs: audioContext?.baseLatency !== undefined ? audioContext.baseLatency * 1000 : null, clockRttMs: sourceClock.best?.rtt ?? null, clockUncertaintyMs: sourceClock.best ? sourceClock.best.rtt / 2 : null,
        visibility: document.visibilityState, backgroundMode, mediaPlaying: isPlaying(), naturalMs, extraDelayMs: serverCompensation ? senderDelayMs : addedDelaySeconds() * 1000, commonTargetMs, hardwareCorrectionMs: hardwareMs, sourceTimingAvailable: !fallbackTiming, measurementAgeMs: measuredAt ? performance.now() - measuredAt : null, compensationOwner: serverCompensation ? 'host' : 'browser',
        estimatedAlignmentErrorMs: naturalMs === null ? null : naturalMs + hardwareMs + addedDelaySeconds() * 1000 - commonTargetMs
      };
      el('rtt').textContent = data.rttMs === null ? '—' : `${Math.round(data.rttMs)} ms`;
      el('buffer').textContent = buffer === null ? '—' : `${Math.round(buffer)} ms`;
      el('loss').textContent = loss === null ? '—' : `${loss.toFixed(1)} %`;
      send({ type: 'metrics', data });
      // A stalled transport rejoins live instead of replaying a growing backlog.
      if (received === stats.lastPackets) stats.stalled = (stats.stalled || 0) + 1; else stats.stalled = 0;
      stats.lastPackets = received;
      if (stats.stalled >= 4) reconnect('音频中断，正在重连…');
    } catch { /* Connection changes while collecting stats are expected. */ }
  }
  async function receive(message, currentGeneration) {
    if (currentGeneration !== generation) return;
    switch (message.type) {
      case 'welcome': {
        wsReady = true;
        saveToken(token);
        el('title').textContent = message.name; document.title = `${message.name} · 一起听`;
        void media.update(message.nowPlaying, token, message.name);
        applyHostState(message.nowPlaying, message.hostControl);
        targetMs = message.bufferMs; syncEnabled = message.syncEnabled !== false; commonTargetMs = message.syncTargetMs || 250; playoutTargetMs = commonTargetMs; resetSyncLock(); timelineStartMs = message.timelineStartMs ?? 40;
        serverCompensation = message.serverCompensation === true;
        localMonitorOnly = message.localMonitorOnly === true;
        if (localMonitorOnly) {
          el('listen').disabled = true; el('listen').textContent = '由桌面端播放';
          el('syncStatus').textContent = '主机预览模式';
        }
        const bitrate = Number.isFinite(message.bitrate) ? message.bitrate : 256000;
        el('tech').textContent = `Opus ${Math.round(bitrate / 1000)}kbps · 48kHz · 立体声 · ${message.frameMs}ms 帧 · 局域网直连`;
        const peer = new RTCPeerConnection({ iceServers: [], bundlePolicy: 'max-bundle' }); pc = peer;
        const transceiver = peer.addTransceiver('audio', { direction: 'recvonly' });
        const opus = RTCRtpReceiver.getCapabilities?.('audio')?.codecs?.filter(c => c.mimeType.toLowerCase() === 'audio/opus');
        if (opus?.length && transceiver.setCodecPreferences) transceiver.setCodecPreferences(opus);
        peer.onicecandidate = e => { if (e.candidate && currentGeneration === generation) send({ type: 'candidate', candidate: e.candidate.toJSON() }); };
        peer.ontrack = e => {
          if (currentGeneration !== generation) return;
          stream = e.streams[0] || new MediaStream([e.track]); applyBuffer();
          if (!paused) void play();
        };
        peer.onconnectionstatechange = () => {
          if (currentGeneration !== generation) return;
          connected = peer.connectionState === 'connected';
          if (connected) {
            retries = 0;
            if (localMonitorOnly) status('主机预览', '主机由桌面端播放，网页不重复出声', true);
            else if (isPlaying() && !paused && syncEnabled && !syncReady) status('正在同步', '对齐后自动出声…', true);
            else status(isPlaying() && !paused ? '正在收听' : '已连接', paused ? '已暂停收听' : isPlaying() ? '已同步收听' : '点「开始收听」开始播放', true);
          } else if (['failed', 'disconnected'].includes(peer.connectionState)) reconnect();
        };
        const offer = await peer.createOffer();
        // Request stereo explicitly; opus/48000/2 alone does not enable stereo receive in Chromium.
        offer.sdp = offer.sdp.replace(/(a=fmtp:\d+[^\r\n]*useinbandfec=1[^\r\n]*)/g, `$1;stereo=1;sprop-stereo=1;maxaveragebitrate=${bitrate}`);
        await peer.setLocalDescription(offer);
        send({ type: 'offer', sdp: offer.sdp });
        send({ type: 'visibility', hidden: document.hidden });
        statsTimer = setInterval(stats, 2000); syncTimer = setInterval(syncTick, 200); progressTimer = setInterval(renderHostProgress, 250);
        pingTimer = setInterval(() => {
          if (sourceClock.samples.length < 6 || performance.now() - lastPing >= 2000) { lastPing = performance.now(); send({ type: 'ping', clientMs: lastPing }); }
        }, 250);
        send({ type: 'ping', clientMs: performance.now() });
        break;
      }
      case 'answer':
        await pc.setRemoteDescription({ type: 'answer', sdp: message.sdp });
        for (const c of candidates) await pc.addIceCandidate(c); candidates = []; applyBuffer(); break;
      case 'candidate':
        if (pc?.remoteDescription) await pc.addIceCandidate(message.candidate); else candidates.push(message.candidate); break;
      case 'pong': {
        const now = performance.now(); sourceClock.observe(message.clientMs, message.serverReceiveMs, message.serverSendMs, now);
        const best = sourceClock.best;
        if (best) el('clock').textContent = `校时往返 ${best.rtt.toFixed(1)}ms · 误差 ±${(best.rtt / 2).toFixed(1)}ms`;
        break;
      }
      case 'timeline':
        if (message.compensation) {
          senderDelayMs = message.compensation.senderMs;
          plannedSenderDelayMs = message.compensation.plannedMs ?? senderDelayMs;
          hostCompensationReady = message.compensation.ready === true;
        }
        if (message.sync) { commonTargetMs = message.sync.targetMs; playoutTargetMs = message.sync.playoutTargetMs ?? commonTargetMs; desiredTargetMs = message.sync.desiredMs; syncDirection = message.sync.direction; referenceDevice = message.sync.referenceDevice; el('groupTarget').textContent = `${Math.round(commonTargetMs)} ms`; }
        void media.update(message.nowPlaying, token);
        applyHostState(message.nowPlaying, message.hostControl);
        if (!localMonitorOnly) syncTick();
        if (message.audio?.error) status('主机音频异常', '请主机重新开启广播');
        else if (message.audio?.capture?.includes('重试')) status('等待主机音频', '主机输出设备恢复中…');
        break;
      case 'host-state':
        if (message.nowPlaying) void media.update(message.nowPlaying, token);
        applyHostState(message.nowPlaying, message.hostControl);
        break;
      case 'control-result':
        if (message.nowPlaying) void media.update(message.nowPlaying, token);
        applyHostState(message.nowPlaying, message.hostControl, message.action === 'seek');
        if (message.message) showRemoteFeedback(message.message, !message.ok);
        break;
      case 'ended':
        ended = true; generation++; clearTimeout(retryTimer); retryTimer = null;
        await cleanup(); el('listen').textContent = '广播已结束'; el('listen').disabled = true;
        status('广播已结束', '主机已停止广播'); break;
    }
  }
  async function connect() {
    if (ended) return;
    const currentGeneration = ++generation;
    await cleanup();
    if (!token.match(/^[a-f0-9]{64}$/i)) {
      status('需要加入链接', '请扫码或输入主机加入链接'); el('listen').disabled = true; return;
    }
    if (!window.RTCPeerConnection) {
      status('浏览器不支持', '当前浏览器不支持 WebRTC'); el('listen').disabled = true; return;
    }
    status('正在连接', '连接局域网主机…');
    el('listen').disabled = false; el('listen').textContent = '开始收听 ↗';
    const socket = new WebSocket(`${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/signal`); ws = socket;
    let chain = Promise.resolve();
    socket.onopen = () => { if (currentGeneration === generation) send({ type: 'hello', token, name: clientName }); };
    socket.onmessage = e => { chain = chain.then(() => receive(JSON.parse(e.data), currentGeneration)).catch(error => { if (currentGeneration !== generation) return; console.warn('Broadcast negotiation:', error); reconnect('连接失败，正在重试…'); }); };
    socket.onclose = e => {
      if (currentGeneration !== generation) return;
      if (e.code === 1008) {
        clearSavedToken();
        ended = true; void cleanup(); status('链接已失效', '请重新扫描主机二维码'); el('listen').disabled = true;
      } else reconnect('连接中断，正在重连…');
    };
    socket.onerror = () => { /* onclose schedules bounded-backoff reconnection. */ };
  }
  function pauseListening() {
    paused = true;
    resetSyncLock();
    if (audioContext && gain) gain.gain.setTargetAtTime(0, audioContext.currentTime, 0.03);
    if (mediaOutput) { mediaOutput.muted = syncEnabled; mediaOutput.pause(); }
    fallback?.pause();
    send({ type: 'sync-report', data: { playing: false } });
    el('listen').textContent = '继续收听 ↗'; status('已暂停', '点击继续后重新对齐播放', connected);
  }
  window.DormCastPlayer = { play: () => void play(), pause: pauseListening, toggle: () => { if (isPlaying()) pauseListening(); else void play(); } };
  media.init(() => void play(), pauseListening, targetSec => commitHostSeek(targetSec));
  el('listen').addEventListener('click', async () => { if (isPlaying()) pauseListening(); else await play(); });
  el('hostPrev').addEventListener('click', () => {
    if (!isRemoteActive() || (hostNowPlaying.HasSession && !hostNowPlaying.CanPrevious)) return;
    sendHostControl({ action: 'previous' });
  });
  el('hostPlayPause').addEventListener('click', () => {
    if (!isRemoteActive()) return;
    if (hostNowPlaying.HasSession && !hostNowPlaying.CanPlay && !hostNowPlaying.CanPause) return;
    const action = hostNowPlaying.HasSession ? (hostNowPlaying.Playing ? 'pause' : 'play') : 'toggle';
    sendHostControl({ action });
  });
  el('hostNext').addEventListener('click', () => {
    if (!isRemoteActive() || (hostNowPlaying.HasSession && !hostNowPlaying.CanNext)) return;
    sendHostControl({ action: 'next' });
  });
  el('hostSeek')?.addEventListener('pointerdown', () => { if (canRemoteSeek()) seekDragging = true; });
  el('hostSeek')?.addEventListener('pointercancel', () => { seekDragging = false; renderHostProgress(); });
  el('hostSeek')?.addEventListener('input', e => {
    if (!canRemoteSeek()) return;
    seekDragging = true;
    const permille = Math.max(0, Math.min(1000, Number(e.target.value) || 0));
    const targetSec = (permille / 1000) * hostNowPlaying.DurationSeconds;
    el('hostElapsed').textContent = formatTime(targetSec);
    el('hostSeek').setAttribute('aria-valuetext', `${formatTime(targetSec)} / ${formatTime(hostNowPlaying.DurationSeconds)}`);
  });
  el('hostSeek')?.addEventListener('change', e => {
    seekDragging = false;
    if (!canRemoteSeek()) { renderHostProgress(); return; }
    const permille = Math.max(0, Math.min(1000, Number(e.target.value) || 0));
    const targetSec = (permille / 1000) * hostNowPlaying.DurationSeconds;
    commitHostSeek(targetSec);
  });
  el('hostSeek')?.addEventListener('pointerup', () => {
    if (seekDragging) {
      setTimeout(() => {
        if (seekDragging) { seekDragging = false; renderHostProgress(); }
      }, 0);
    }
  });
  el('hostMute').addEventListener('click', () => {
    const nextMuted = !remoteControl.volume.muted;
    lastVolumeInputAt = performance.now();
    remoteControl.volume.muted = nextMuted;
    el('hostMute').classList.toggle('is-muted', nextMuted);
    el('hostVolIcon').hidden = nextMuted;
    el('hostMuteIcon').hidden = !nextMuted;
    el('hostVolumeValue').textContent = nextMuted ? '静音' : `${el('hostVolume').value}%`;
    sendHostControl({ action: 'mute', muted: nextMuted });
  });
  el('hostVolDown').addEventListener('click', () => {
    const nextPct = Math.max(0, Number(el('hostVolume').value) - 5);
    lastVolumeInputAt = performance.now();
    el('hostVolume').value = String(nextPct);
    el('hostVolumeValue').textContent = `${nextPct}%`;
    sendHostControl({ action: 'volume-step', delta: -0.05 });
  });
  el('hostVolUp').addEventListener('click', () => {
    const nextPct = Math.min(100, Number(el('hostVolume').value) + 5);
    lastVolumeInputAt = performance.now();
    el('hostVolume').value = String(nextPct);
    el('hostVolumeValue').textContent = `${nextPct}%`;
    el('hostMute').classList.remove('is-muted');
    el('hostVolIcon').hidden = false;
    el('hostMuteIcon').hidden = true;
    sendHostControl({ action: 'volume-step', delta: 0.05 });
  });
  el('hostVolume').addEventListener('pointerdown', () => { volumeDragging = true; });
  el('hostVolume').addEventListener('pointerup', () => { volumeDragging = false; });
  el('hostVolume').addEventListener('pointercancel', () => { volumeDragging = false; });
  el('hostVolume').addEventListener('input', e => {
    const pct = Math.max(0, Math.min(100, Math.round(Number(e.target.value) || 0)));
    lastVolumeInputAt = performance.now();
    el('hostVolumeValue').textContent = `${pct}%`;
    if (pct > 0) {
      remoteControl.volume.muted = false;
      el('hostMute').classList.remove('is-muted');
      el('hostVolIcon').hidden = false;
      el('hostMuteIcon').hidden = true;
    }
    pendingVolumeLevel = pct / 100;
    if (!volumeTimer) volumeTimer = setTimeout(flushVolume, 60);
  });
  el('hostVolume').addEventListener('change', e => {
    volumeDragging = false;
    const pct = Math.max(0, Math.min(100, Math.round(Number(e.target.value) || 0)));
    lastVolumeInputAt = performance.now();
    pendingVolumeLevel = pct / 100;
    flushVolume();
  });
  el('backgroundMode').addEventListener('change', async e => {
    backgroundMode = e.target.checked;
    try { localStorage.setItem('DormCast.backgroundMode', String(backgroundMode)); } catch {}
    const oldContext = audioContext, oldOutput = mediaOutput, oldSink = silentSink, oldFallback = fallback;
    audioContext = source = gain = delayNode = mediaOutput = mediaDestination = silentSink = fallback = null;
    for (const audio of [oldOutput, oldSink, oldFallback]) {
      if (audio) { audio.removeEventListener('pause', interrupted); audio.pause(); audio.srcObject = null; audio.remove(); }
    }
    oldContext?.removeEventListener('statechange', interrupted);
    if (oldContext) await oldContext.close().catch(() => {});
    resetSyncLock(); ramp = null; plannedDelay = null; playbackStartedAt = 0;
    if (!paused && !localMonitorOnly) await play();
  });
  el('hardwareOffset').addEventListener('change', e => {
    hardwareMs = Math.max(0, Math.min(1000, Number(e.target.value) || 0)); e.target.value = hardwareMs;
    try { localStorage.setItem('DormCast.hardwareOffsetMs', String(hardwareMs)); } catch {}
    syncTick();
  });
  el('reconnect').addEventListener('click', () => { clearTimeout(retryTimer); retryTimer = null; ended = false; retries = 0; paused = false; void connect(); });
  window.addEventListener('online', () => { if (!connected && !ended) reconnect(); });
  window.addEventListener('hashchange', () => {
    const next = new URLSearchParams(location.hash.slice(1)).get('join') || '';
    if (next !== token) { token = next; ended = false; retries = 0; clearTimeout(retryTimer); retryTimer = null; void connect(); }
  });
  window.addEventListener('pagehide', () => { generation++; clearTimeout(retryTimer); void cleanup(); });
  window.addEventListener('pageshow', e => { if (e.persisted && !ended) void connect(); });
  document.addEventListener('visibilitychange', () => {
    send({ type: 'visibility', hidden: document.hidden });
    if (!document.hidden) {
      naturalWindow = []; sourceClock = new SourceClock(); lastPing = 0;
      send({ type: 'ping', clientMs: performance.now() });
      el('syncStatus').textContent = '已回前台，正在重新校时';
      if (!connected && !ended) reconnect(); else interrupted();
    } else if (serverCompensation) el('syncStatus').textContent = '后台持续补偿中';
  });
  void connect();
})();

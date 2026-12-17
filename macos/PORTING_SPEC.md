# DormCast macOS Porting Specification (`PORTING_SPEC.md`)

This document specifies the exact wire protocols, audio/sync algorithms, security boundaries, update rules, and UI behaviors required for the native macOS Swift (`DormCast`) port so it is 100% wire-compatible with the Windows host/receiver (`src/DormCast/`, `src/DormCast.Desktop/`), Android receiver (`android/`), and web browser client (`src/DormCast/wwwroot/`).

---

## 1. Platform & Build Environment

- **Target OS**: macOS 14.0+ (arm64; CoreAudio Process Tap requires macOS 14.2+ with fallback to physical/virtual input device capture on 14.0–14.1).
- **Toolchain**: Swift 5 language mode under Swift 6.4+ CommandLineTools (zero Xcode.app dependency), `swift-tools-version: 5.10`.
- **Static Dependencies**:
  - `libopus.a` (`/opt/homebrew/opt/opus/lib/libopus.a`, headers `/opt/homebrew/opt/opus/include/opus/opus.h`)
  - `libssl.a` & `libcrypto.a` (`/opt/homebrew/opt/openssl@3/lib/libssl.a`, `/opt/homebrew/opt/openssl@3/lib/libcrypto.a`, headers `/opt/homebrew/opt/openssl@3/include/openssl/*.h`) for WebRTC DTLS-SRTP (`webrtc-net`).
  - Zero dynamic Homebrew `.dylib` runtime dependencies (`otool -L` must show only system `/System/Library/Frameworks/...` and `/usr/lib/...`).
- **System Frameworks**: `CoreAudio`, `AudioToolbox`, `AVFoundation`, `MediaPlayer`, `CoreImage`, `Network`, `Security`, `AppKit`, `SwiftUI`, `UserNotifications`, `IOKit`.

---

## 2. Network & HTTP/WebSocket Server (`BroadcastServer`)

### 2.1 Transport & Limits
- Binds exclusively to the selected private IPv4 `LanInterface.address` on `options.port` (default `8080`, valid `1024...65535`).
- Max HTTP request body / WebSocket signaling frame size: **32,768 bytes** (32 KiB).
- Max concurrent HTTP connections: **48**; request headers timeout: **8 seconds**.
- Max concurrent active WebSocket listener sessions (`_slots`): **16** (returns HTTP `429` if exhausted, `503` if server is stopping).
- WebSocket keep-alive ping interval: **15 seconds** (timeout **45 seconds**).

### 2.2 Security Checks (Applied to Every Request)
1. **Same-Subnet IPv4 Check** (`LanInterface.contains(remoteIP)`):
   - Unmap IPv4-mapped IPv6 (`::ffff:a.b.c.d` -> `a.b.c.d`).
   - Must be IPv4 AND private RFC 1918 (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`).
   - Must match `(remoteIP & nicMask) == (nicAddress & nicMask)`.
   - On failure: **HTTP `403`**.
2. **Host Header Check**:
   - `Host` hostname must equal `nic.address` OR `identity.hostName` (`dormcast-<hex>.local`, case-insensitive).
   - `Host` port must equal `options.port`.
   - On failure: **HTTP `403`**.
3. **Response Security Headers** (set on all HTTP responses):
   ```
   Cache-Control: no-store
   X-Content-Type-Options: nosniff
   Referrer-Policy: no-referrer
   Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self' ws://<Request.Host>; media-src 'self' blob:; img-src 'self' data: blob:; frame-ancestors 'none'; base-uri 'none'
   ```
4. **Origin Header Check on WebSocket Upgrades**:
   - `/signal`: `Origin` MUST be present and equal `http://<Request.Host>`. Otherwise **HTTP `403`**.
   - `/stream`: If `Origin` header is non-empty, it MUST equal `http://<Request.Host>`. Empty `Origin` is allowed (for native clients). Otherwise **HTTP `403`**.

### 2.3 HTTP Endpoints
Note: Upstream `BroadcastServer.cs` does **not** expose `/ws` or `/api/*`; WebSocket signaling uses `/signal` and native streaming uses `/stream`.

| Method & Path | Auth | Response / Behavior |
|---|---|---|
| `WS /signal` | First message `hello` with 64-hex token | WebRTC browser signaling & JSON telemetry/control |
| `WS /stream` | First message `hello` (optional 64-hex token; if non-empty must match) | Native timeline raw Opus binary + JSON control/sync |
| `GET /cover/{revision}` | `Authorization: Bearer <64-hex-token>` (constant-time compare; `401` on fail) | `404` if missing/mismatch; else image bytes with `Content-Type` (`image/jpeg`, `image/png`, `image/webp`, `image/gif`) |
| `GET /`, `GET /index.html` | None | `wwwroot/index.html` (`text/html; charset=utf-8`) |
| `GET /app.js` | None | `wwwroot/app.js` (`text/javascript; charset=utf-8`) |
| `GET /sync.js` | None | `wwwroot/sync.js` (`text/javascript; charset=utf-8`) |
| `GET /theme.js` | None | `wwwroot/theme.js` (`text/javascript; charset=utf-8`) |
| `GET /media.js` | None | `wwwroot/media.js` (`text/javascript; charset=utf-8`) |
| `GET /style.css` | None | `wwwroot/style.css` (`text/css; charset=utf-8`) |
| `GET /apple-touch-icon.png` | None | `wwwroot/apple-touch-icon.png` (`image/png`) |
| `GET /favicon.png` | None | `wwwroot/favicon.png` (`image/png`) |
| `GET /icon-192.png` | None | `wwwroot/icon-192.png` (`image/png`) |
| `GET /icon-512.png` | None | `wwwroot/icon-512.png` (`image/png`) |
| `GET /manifest.webmanifest` | None | `wwwroot/manifest.webmanifest` (`application/manifest+json`) |
| Any other `GET` | — | `404` |
| Non-`GET` (except WS upgrade) | — | `405` |

---

## 3. WebSocket Protocols (`/signal` & `/stream`)

### 3.1 Handshake & Limits
- Text frames max **32,768 bytes**, JSON max depth **12**.
- `hello` must arrive within **5 seconds** of WebSocket accept.
- On `/signal`: `hello.type == "hello"` AND `Authenticate(hello.token) == true` (constant-time 32-byte compare against `identity.token`). Failure closes WebSocket with **1008 (`PolicyViolation`)** and reason `"加入链接无效，请重新扫码"`.
- On `/stream`: `hello.type == "hello"` AND `(token.isEmpty || Authenticate(token))`. Failure closes with **1008 (`PolicyViolation`)** and reason `"加入链接无效，请重新扫码"`.
- Client `name`: strip control characters, truncate to max **80** characters (default `"浏览器"` on `/signal`, `"原生客户端"` on `/stream`).
- On `/signal`: WebRTC `offer` must arrive within **12 seconds** of `hello` (early `candidate`, `control`, `ping`, `visibility` messages may arrive before `offer`; max **32** early candidates buffered).
- `LocalPreview`: On `/signal`, `localPreview = options.hostPlayback && (remoteIP == nic.address)`. Local preview sessions do NOT increment `connectedCount` and receive `localMonitorOnly: true`.

### 3.2 `NowPlayingInfo` & `HostControlState` JSON Wire Schema
> **Important C# Serialization Detail**: In upstream `BroadcastServer`, `JsonSerializer.SerializeToUtf8Bytes(wire)` uses default `System.Text.Json` naming, so anonymous wrapper keys (`type`, `nowPlaying`, `hostControl`) are **camelCase**, while `NowPlayingInfo` and `HostControlState` record properties are **PascalCase** (`Title`, `Artist`, `Album`, `Source`, `Playing`, `CoverRevision`, `PositionSeconds`, `DurationSeconds`, `HasSession`, `CanPlay`, `CanPause`, `CanPrevious`, `CanNext`, `Enabled`, `Volume.{Available,Level,Muted,DeviceName}`).
> `wwwroot/media.js` specifically reads `info.Title`, `info.Artist`, `info.Album`, `info.CoverRevision` in **PascalCase**, while `app.js` and `NativeTimelinePlayer.kt` accept both PascalCase and camelCase. Therefore, the macOS host **MUST serialize `NowPlayingInfo` and `HostControlState` fields in PascalCase** on the wire, and the macOS receiver **should decode case-insensitively / tolerate both**.

```json
"nowPlaying": {
  "Title": "Song Title",
  "Artist": "Artist Name",
  "Album": "Album Name",
  "Source": "com.apple.Music",
  "Playing": true,
  "CoverRevision": "0123456789abcdef",
  "PositionSeconds": 42.5,
  "DurationSeconds": 210.0,
  "HasSession": true,
  "CanPlay": true,
  "CanPause": true,
  "CanPrevious": true,
  "CanNext": true
},
"hostControl": {
  "Enabled": true,
  "Volume": {
    "Available": true,
    "Level": 0.65,
    "Muted": false,
    "DeviceName": "MacBook Pro Speakers"
  }
}
```
- `CoverRevision`: 16 lowercase hex chars (`SHA256(coverBytes).prefix(8)`), or `null`. Max cover payload **2 MiB** (`2 * 1024 * 1024`). Text fields (`Title`, `Artist`, `Album`, `Source`) stripped of control chars, max 240 chars.

### 3.3 Client -> Server Messages (Both `/signal` and `/stream`)

1. **`hello`**:
   ```json
   { "type": "hello", "token": "<64-hex>", "name": "MacBook" }
   ```
2. **`ping`** (NTP 4-timestamp clock probe):
   ```json
   { "type": "ping", "clientMs": 12345.678 }
   ```
3. **`control`** (Host remote playback/volume control):
   ```json
   { "type": "control", "action": "play|pause|toggle|previous|next|volume|volume-step|mute|mute-toggle", "level": 0.5, "delta": 0.05, "muted": true }
   ```
   - `play`/`pause`/`toggle`/`previous`/`next`: debounced within **120 ms** if identical action repeats.
   - `volume`: `level` finite in `[-0.001, 1.001]`, clamped `[0, 1]`. Setting `level > 0` unmutes.
   - `volume-step`: `delta` finite in `[-1, 1]`, rounded to nearest `0.01`, clamped `[0, 1]`.
   - `mute` / `mute-toggle`: sets or toggles mute.
   - Server responds with `control-result` to sender and broadcasts `host-state` to all OTHER authenticated sessions (`excludeSessionId`).
4. **`sync-report`**:
   ```json
   {
     "type": "sync-report",
     "data": {
       "playing": true,
       "naturalMs": 145.2,
       "uncertaintyMs": 2.4,
       "outputLatencyMs": 32.0,
       "hardwareCorrectionMs": 0,
       "clockRttMs": 4.8,
       "clockUncertaintyMs": 2.4,
       "alignmentErrorMs": -0.3,
       "compensationOwner": "native-timeline-macos"
     }
   }
   ```
   - On `/signal`: host computes `baseline = max(0, naturalMs - peer.sendDelayMs)` before calling `SyncCoordinator.report(...)`.
   - On `/stream`: host passes `max(0, naturalMs)` directly (`sendDelayMs == 0`) and stores `data` into session `metrics`.
5. **WebRTC-only C2S on `/signal`**:
   - `offer`: `{ "type": "offer", "sdp": "<SDP>" }` (must have 1 `m=audio` and `a=recvonly`).
   - `candidate`: `{ "type": "candidate", "candidate": { "candidate": "...", "sdpMid": "0", "sdpMLineIndex": 0 } }`.
   - `visibility`: `{ "type": "visibility", "hidden": true }`.
   - `metrics`: `{ "type": "metrics", "data": { ...PeerMetrics... } }`.

### 3.4 Server -> Client Messages

1. **`welcome` on `/signal`**:
   ```json
   {
     "type": "welcome",
     "id": "a1b2c3d4",
     "name": "宿舍之音",
     "bufferMs": 60,
     "frameMs": 20,
     "bitrate": 256000,
     "sampleRate": 48000,
     "serverMs": 1042.5,
     "syncEnabled": true,
     "serverCompensation": true,
     "syncTargetMs": 250.0,
     "timelineStartMs": 40,
     "localMonitorOnly": false,
     "nowPlaying": { ... },
     "hostControl": { ... }
   }
   ```
2. **`welcome` on `/stream`**:
   ```json
   {
     "type": "welcome",
     "protocol": "timeline-v1",
     "id": "a1b2c3d4",
     "name": "宿舍之音",
     "coverToken": "<64-hex>",
     "frameMs": 20,
     "sampleRate": 48000,
     "channels": 2,
     "bitrate": 256000,
     "serverMs": 1042.5,
     "syncEnabled": true,
     "syncTargetMs": 250.0,
     "playoutTargetMs": 250.0,
     "timelineStartMs": 40,
     "nowPlaying": { ... },
     "hostControl": { ... }
   }
   ```
3. **`pong`**:
   ```json
   { "type": "pong", "clientMs": 12345.678, "serverReceiveMs": 1042.1, "serverSendMs": 1042.2 }
   ```
4. **`timeline`** (sent every **1000 ms**; also sent immediately on `/signal` after `sync-report` when `playing && !compensationReady`):
   ```json
   {
     "type": "timeline",
     "serverMs": 2042.5,
     "audio": {
       "device": "MacBook Pro Speakers",
       "capture": "Process Tap · 48kHz · 立体声",
       "frameMs": 20,
       "sampleRate": 48000,
       "channels": 2,
       "bitrate": 256000,
       "masterGain": 1.0,
       "capturedSamples": 96000,
       "peak": 0.42,
       "actualCaptureBufferMs": 10.67,
       "captureDiscontinuities": 0,
       "frames": 100,
       "sourceSamples": 96000,
       "bufferMs": 12.0,
       "droppedPcmMs": 0.0,
       "underrunFrames": 0,
       "skippedFrames": 0,
       "maxEncodeMs": 0.45,
       "error": null
     },
     "nowPlaying": { ... },
     "hostControl": { ... },
     "compensation": {
       "senderMs": 140.0,
       "plannedMs": 140.0,
       "baselineMs": 50.0,
       "background": false,
       "ready": true
     },
     "sync": {
       "enabled": true,
       "targetMs": 250.0,
       "playoutTargetMs": 250.0,
       "desiredMs": 250.0,
       "direction": "stable",
       "referenceDevice": "MacBook · a1b2",
       "measuredDevices": 1,
       "maximumMs": 2000.0
     }
   }
   ```
   - Note: `/stream` `timeline` omits the `compensation` field.
   - On `/signal`: `initialHoldMs = syncEnabled ? clamp(initialSync.playoutTargetMs - 110, 0, 1800) : 0`. `converged = samples(id) >= 3 && abs(senderMs - plannedMs) <= 12`.
5. **`host-state`**: `{ "type": "host-state", "nowPlaying": { ... }, "hostControl": { ... } }`
6. **`control-result`**: `{ "type": "control-result", "ok": true, "action": "next", "message": "已切到下一首", "hostControl": { ... }, "nowPlaying": { ... } }`
7. **`answer` & `peer-state`** (`/signal` only):
   - `{ "type": "answer", "sdp": "<SDP>" }`
   - `{ "type": "peer-state", "state": "new|connecting|connected|disconnected|failed|closed" }`
8. **`ended`**: `{ "type": "ended", "message": "主机已停止广播" }`

### 3.5 `/stream` Binary Audio Packet Format
Every Opus frame on `/stream` is sent as a single **WebSocket Binary** frame:

| Offset | Size | Endianness | Type | Meaning |
|---|---|---|---|---|
| `0` | 4 bytes | **Little-Endian** | `uint32` | `rtpTimestamp` (48 kHz monotonic source sample index mod `2^32`) |
| `4` | 4 bytes | **Little-Endian** | `uint32` | `duration` (samples per frame: `960` for 20 ms, `480` for 10 ms) |
| `8` | `N - 8` bytes | — | `[UInt8]` | Raw Opus packet (48 kHz, 2 ch, 256 kbps; encoder max 1200 B, wire buffer max 2048 B) |

---

## 4. `ClientSnapshot` & `PeerMetrics` JSON Schema

Used by `BroadcastHost.clients` / `BroadcastServer.clients` for diagnostics and `ClientDetail` UI cards:

```json
{
  "id": "a1b2c3d4",
  "name": "iPhone / iPad",
  "state": "connected | authenticating | 主机网页预览 | 原生时间轴",
  "localPreview": false,
  "background": false,
  "sendDelayMs": 140.0,
  "plannedSendDelayMs": 140.0,
  "baselineMs": 50.0,
  "metricsAgeMs": 320.0,
  "measurementAgeMs": 210.0,
  "metrics": { ... },
  "sentFrames": 500,
  "droppedFrames": 0
}
```
`metrics` (`PeerMetrics`) fields read by `ClientDetail`:
- `rttMs`, `jitterMs`, `bufferMs`, `lossPercent`, `packetsReceived`, `packetsLost`, `concealedSamples`, `totalSamplesReceived`, `audioEnergy`, `targetMs`, `bufferHintSupported`, `outputLatencyMs`, `browserBaseLatencyMs`, `clockRttMs`, `clockUncertaintyMs`, `visibility`, `backgroundMode`, `mediaPlaying`, `naturalMs`, `extraDelayMs`, `commonTargetMs`, `hardwareCorrectionMs`, `sourceTimingAvailable`, `measurementAgeMs`, `compensationOwner`, `estimatedAlignmentErrorMs`.

---

## 5. LAN Discovery & `JoinIdentity`

### 5.1 `JoinIdentity` & `.local` Hostname Derivation
- **Machine Key**: Read macOS `IOPlatformUUID` from `IOServiceMatching("IOPlatformExpertDevice")` (`kIOPlatformUUIDKey`), fallback to persisted UUID / `Host.current().localizedName`.
- **Fingerprint**: `SHA256(UTF8("DormCast machine identity v1:" + machineKey)).lowercasedHex()` (64 chars).
- **HostName**: `"dormcast-\(fingerprint.prefix(16)).local"` (validated by `^dormcast-[a-f0-9]{8,24}\.local$`).
- **Token**: 32 cryptographically random bytes (`SecRandomCopyBytes`), lowercase hex (64 chars, `^[a-f0-9]{64}$`).
- **Persistence**: Primary file `~/Library/Application Support/DormCast/join-identity.json` (atomic `.tmp` + rename) + macOS Keychain backup (`service = "com.dormcast.identity"`, `account = "JoinIdentity"`) so identity & QR links survive deleting Application Support, while rejecting copied files whose `machineFingerprint` doesn't match the current Mac.

### 5.2 mDNS / DNS-SD Service Format (`LanHostDiscovery` & `StableAddressPublisher`)
Upstream `StableAddressPublisher` and `LanHostDiscovery` / Android `LanDiscovery.kt` use **mDNS (UDP multicast `224.0.0.251`, port `5353`, IPv4)** — there is no custom UDP broadcast packet.
- **Service Type**: `_http._tcp` (`.local.`)
- **Instance Name**: `<hostPrefix>-<port>` (e.g. `dormcast-a1b2c3d4e5f60708-8080`)
- **Records**:
  - `PTR`: `_http._tcp.local.` -> `<instance>._http._tcp.local.` (TTL 120s)
  - `SRV`: `<instance>._http._tcp.local.` -> target `dormcast-<fp16>.local.`, port `<options.port>` (TTL 120s)
  - `A`: `dormcast-<fp16>.local.` -> `<nic.address>` (single private RFC 1918 IPv4, TTL 120s)
  - `TXT`:
    - If trimmed `roomName` is printable ASCII (`0x20...0x7E`): `name=<roomName>` (max 240 chars)
    - Otherwise: `name_b64=<Base64(UTF8(roomName))>` (UTF-8 truncated on codepoint boundary to <= 180 bytes before Base64)
- **Publisher Verification**:
  - Probe budget: `1500 ms` (2 attempts, follow-up announce at `400 ms`).
  - Verifies mDNS resolution on the chosen `LanInterface`.
  - Sets `fixedAddressAvailable = true`, `addressStatus = "固定地址已就绪"` on success; else `false`, `"固定地址不可用，已切换 IPv4"`.
- **Discovery Filtering (`LanHostDiscovery`)**:
  - Browse `_http._tcp.local.`.
  - Keep instances whose name starts with `"dormcast-"` (case-insensitive).
  - Resolve IPv4 address (must pass `LanInterface.isPrivate(ip)`).
  - Read TXT `name_b64` (Base64 UTF-8) first, fallback to `name`. Fallback `displayName` to `serviceName`.

---

## 6. Audio Pipeline & Synchronization State Machine

### 6.1 Audio Encoding (`AudioEngine`)
- Format: **48,000 Hz**, **2 channels** (stereo), `Float32` interleaved PCM.
- `TimelineStartMs = 40`, `DefaultFrameMs = 20` (`frameSize = 960` samples/ch), `BitrateBps = 256000`.
- `PcmRing` capacity: `48000 * 2 * 60 / 1000` = **5,760 floats** (60 ms stereo). Clears ring if capture packet gap `> 80 ms` or `DataDiscontinuity`.
- Opus encoder settings: `OPUS_APPLICATION_AUDIO`, `Bitrate = 256000`, `Complexity = 8`, `Signal = OPUS_SIGNAL_MUSIC`, `VBR = 1`, `ConstrainedVBR = 1`, `DTX = 0`, `InbandFEC = 1`, `PacketLossPct = 5`.
- When `encodeLocalMonitor == true`: second independent Opus encoder (no FEC/PLC needed) encodes **unscaled** PCM before `masterGain` multiplication; network encoder encodes `pcm * masterGain`.
- `rtpTimestamp = UInt32(truncatingIfNeeded: sampleIndex)` incremented by `frameSize` per tick; skipped ticks advance `sampleIndex` and clear ring.
- macOS Capture:
  - Prefer CoreAudio Process Tap (`AudioHardwareCreateProcessTap` + `CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcessObject])`, `muteBehavior = .mutedWhenTapped` or `.unmuted` depending on `hostPlayback` — or `.muted` while `HostMonitor` renders via physical output) on macOS 14.2+.
  - Also support selecting any input/loopback audio device (`AVCaptureDevice` / CoreAudio input device).

### 6.2 `SyncCoordinator`, `PathLatency`, `HostCompensation`
- **`PathLatency`**:
  - Sliding queue of max **5** samples.
  - `median = sorted[(count - 1) / 2]`.
  - If `samples <= 3`: `stableMs = filtered = median`, `last = nowMs`.
  - Else: `alpha = 1 - exp(-clamp(nowMs - last, 0, 3000) / 1500)`, `filtered += (median - filtered) * alpha`.
  - If `samples >= 3 && abs(filtered - stableMs) >= 5`: `stableMs = round(filtered / 2) * 2` (2 ms quantization).
- **`SyncCoordinator`**:
  - Constants: `MinimumMs = 250`, `MaximumMs = 2000`, `MarginMs = 60`.
  - `report(...)`: if `!playing` -> remove device and return `false`. Reject if non-finite, `naturalMs < 0 || naturalMs > 1940`, or `uncertaintyMs < 0 || uncertaintyMs > 50`.
  - `getState(nowMs)`:
    - Prune devices where `!background && (nowMs - updatedAt > 15000)`.
    - `slowest = hostMs`, `reference = hostMs > 0 ? "主机扬声器" : "等待设备测量"`.
    - For each device with `path.samples >= 3`: if `path.stableMs > slowest`, update `slowest` & `reference`.
    - `needed = clamp(slowest + 60, 250, 2000)`.
    - `requested = clamp(ceil(needed / 50) * 50, 250, 2000)`.
    - Hysteresis:
      - `pending = (requested > goal && needed > goal + 20) ? +1 : (requested <= goal - 50 && needed < goal - 40) ? -1 : 0`
      - Upward hold duration: **8,000 ms** (`pending == +1`).
      - Downward hold duration: **60,000 ms** (`pending == -1`).
    - Slew `_effective` toward `_goal` at **0.02 ms/ms** (`20 ms/s`, `dt` clamped `[0, 2000]`).
    - `direction`: if `|effective - goal| > 0.1` -> `"increasing"` / `"decreasing"`, else if `pending == 1` -> `"observing"`, `pending == -1` -> `"settling"`, else `"stable"`.
    - `playoutTargetMs = (effective * 10).rounded() / 10`.
- **`HostCompensation`** (WebRTC `/signal` peers only):
  - `MaxRatePerMs = 0.04` (40 ms/s), `desired` clamped `[0, 1960]`, `dt` clamped `[0, 250]`.
  - `ListenerPeer`: bounded queue `2100 / frameMs + 2` frames (`DropOldest`). Drops frame if `elapsed(capturedAt) - delay > 60 ms`.

### 6.3 Native Receiver (`TimelineClock` & `TimelinePcmBuffer`)
- **`TimelineClock`**:
  - Reject if non-finite, `t3 < t0`, `t2 < t1`, or `rtt = (t3 - t0) - (t2 - t1)` outside `[-1, 1000]`.
  - `offset = ((t1 - t0) + (t2 - t3)) / 2`.
  - Keep samples within last `30,000 ms`, max `24` samples.
  - If `samples.count >= 3` and min-RTT sample has `rtt <= 100`: update `lastGoodOffset`.
  - `serverNowMs(localMs) = localMs + offset`.
- **`TimelinePcmBuffer`**:
  - Capacity: `48000 * 4` = **192,000 stereo frames** (4 seconds).
  - Sample-tagged ring: `tags[slot] == sampleIndex` returns stored stereo sample, else `0` (silence).
  - `unwrap(rtpTimestamp, referenceSample)`: `rtp + round((ref - rtp) / 4294967296.0) * 4294967296`.
  - Linear interpolation on fractional `read(position, step, out)`.
  - `ComputePlaybackStep(cursor, desired)`:
    - Snap (`cursor = desired`, `step = 1.0`) if non-finite or `abs(desired - cursor) > 7200` (150 ms).
    - Otherwise `step = 1.0 + clamp((desired - cursor) / 24000.0, -0.015, 0.015)` (±1.5% max rate pull).
  - On initial lock (waits up to 5.0 s for `hasSample(floor(desired))`) and on snap: apply **240-sample** (5 ms) linear fade-in.
  - `desired = (serverNowMs + renderLatencyMs + hwCorrectionMs - timelineStartMs - effectiveTarget) * 48.0`, where `effectiveTarget = syncEnabled ? playoutTargetMs : 120.0`.
  - `naturalMs` in `sync-report`: `outputLatencyMs + hwCorrectionMs + best.rttMs / 2.0 + timelineStartMs`.

---

## 7. `GitHubReleaseClient` Update & Tier Rules

- Repository: `DrivingGodJ/DormCast` (`https://github.com/DrivingGodJ/DormCast/releases/latest`).
- Fetch order:
  1. `GET https://api.github.com/repos/DrivingGodJ/DormCast/releases/latest` (`Accept: application/vnd.github+json`, `X-GitHub-Api-Version: 2026-03-10`, `User-Agent: DormCast/<version>`).
  2. On HTTP/network/timeout error (except `404`), fallback to `GET https://github.com/DrivingGodJ/DormCast/releases/latest/download/update.json`.
  - Timeout: `25s`, max response body: **1 MiB**.
- Filtering & Version Check:
  - Ignore if `draft == true` OR `prerelease == true`.
  - `tag_name` must match `^v[0-9]+\.[0-9]+\.[0-9]+$`; semantic version `(major, minor, patch)` must be strictly `> current`.
- **Importance Tier**:
  - `Important` if `root.importance` (string, case-insensitive) == `"important"`, OR `body` contains `<!-- dormcast-importance:important -->`, `[重要更新]`, or `【重要更新】`.
  - Otherwise `Normal`.
- Asset Validation & Download:
  - Asset URL must exactly equal `https://github.com/DrivingGodJ/DormCast/releases/download/{tag}/{name}`.
  - Redirect final host must be `https://github.com` or `https://*.githubusercontent.com`.
  - Max size: `300 MiB` (desktop/macOS installer), `100 MiB` (Android APK `DormCast-Receiver-<ver>.apk`).
  - `digest` must match `^sha256:[a-fA-F0-9]{64}$`; stream download & verify SHA-256 before moving from `.tmp` to final path.
  - macOS release asset pattern: `DormCast-<ver>-macOS-arm64.dmg` (or `.zip`), plus helper methods for Windows `DormCast-<ver>-Setup-x64.exe` and Android `DormCast-Receiver-<ver>.apk`.

---

## 8. Desktop UI Screens, Copy & Behaviors (`MainWindow*.cs`, `ClientDetail.cs`, `NativeTray.cs`, `docs/ui-design.md`)

### 8.1 Design Philosophy (`docs/ui-design.md`)
- 100% native SwiftUI + AppKit (`DormCastApp`).
- **Liquid Glass (macOS 26+)**: Use official macOS 26+ SwiftUI Liquid Glass APIs (`GlassEffectContainer`, `.glassEffect`, `.glassEffectID`, `.glassEffectTransition`, `.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)`, `.backgroundExtensionEffect`) guarded by `#available(macOS 26.0, *)`, with `.ultraThinMaterial` + subtle 1px border fallback on macOS 14–15.
- Native system light/dark & accent color, native titlebar/sidebar (`NavigationSplitView`).
- Clear hierarchy, single primary action, sufficient contrast, minimal animation, on-demand diagnostics.
- Volume operations run via background endpoint cache with latest-value coalescing (never enumerate audio devices on main thread).

### 8.2 Navigation & Mutual Exclusion
- Window title: `"宿舍之音 · DormCast <version>"`, default size `1200×840` (clamped to screen workArea - 48).
- Left `NavigationSplitView` / sidebar (3 items):
  1. **广播** (`tag: "broadcast"`, SF Symbol `dot.radiowaves.left.and.right`)
  2. **接收** (`tag: "receive"`, SF Symbol `hifispeaker.2`)
  3. **关于** (`tag: "about"`, footer, SF Symbol `info.circle`)
- Bottom shared status bar: `_detail` (initial `"就绪"`).
- **Mode Mutual Exclusion**:
  - When receiving (`receiver != null`): Broadcast page shows warning banner `"接收中，广播已禁用"`, dims content (`opacity 0.52`), disables all broadcast controls & Start button.
  - When broadcasting (`host.running || busy`): Receive page shows warning banner `"广播中，接收已禁用"`, dims content (`opacity 0.52`), disables discovery/URL/connect controls.

### 8.3 Broadcast Page
- **Top 2-Column Bento (`1.25 : 1`)**:
  - **Left Column**:
    - *Player Card*: `148×148` (or `128×128` when width `< 1050`) cover box with `"◉"` fallback, song title (`"等待播放"`), artist, album; `"音量"` row with percentage (`"—"` / `"静音"` / `"75%"`), slider (`0...100`), speaker device name (`"输出设备未连接"`).
    - *Control Card*: state (`"未广播"` / `"● 正在广播"`), network status (`"检测网络…"` / IP / address status); 2 metric columns: `"收听设备"` (`"0 台"`), `"延迟目标"` (`"—"` / `"250 ms"`); primary full-width CTA `"开始广播"` / `"停止广播"` / `"处理中…"` / `"请配置采集设备"` / `"请选择输出设备"`.
  - **Right Column** (*扫码加入 Card*):
    - Header `"扫码加入"` + link mode segmented selector (`"固定地址"` vs `"IPv4"`, disabled when not running or fixed address unavailable; auto-switches to IPv4 with `"固定地址不可用，已自动切换 IPv4"`).
    - White-bordered `164×164` QR code (generated via `CoreImage` `CIQRCodeGenerator`, ECC level M).
    - Read-only wrapping URL text box (placeholder `"开始广播后显示链接"`).
    - `"复制链接"` button (`"链接已复制"`).
    - Client download row: `"下载安卓 APK"` / `"下载 Windows EXE"` + links (`"APK 直链"`, `"EXE 直链"`, `"全部版本"`).
- **Middle Settings Card (`"设置"`, exactly 3 user-facing controls)**:
  1. `"广播名称"` (`TextField`, default `"宿舍之音"`, 1–60 chars)
  2. `"输出设备"` (`Picker`, physical output speakers)
  3. `"允许接收端控制"` (`Toggle`, default ON, `"开启"` / `"关闭"`)
- **Collapsible `"高级选项"` DisclosureGroup (collapsed by default)**:
  - Row 1 (Audio): `"采集设备"` picker (CoreAudio Process Tap default + physical/virtual inputs), `"电脑本机发声"` checkbox (default true), `"主机硬件延迟校正 (ms)"` stepper/field (`0...1000`).
  - Row 2 (Network): `"局域网卡"` picker, `"端口"` field (`1024...65535`), `"刷新网卡与设备"` button.
  - Status row: capture hint (`"正在检测…"` / `"系统音频采集 (Process Tap)"` / `"采集输入：..."`), `"安装虚拟声卡"` button (only shown if no tap/capture device available).
  - `"设备与同步详情"` header + `"导出诊断"` button (`NSSavePanel` -> `DormCast-诊断-yyyyMMdd-HHmmss.json`).
  - **Client Detail Cards** (`ClientDetail.cs`): 5×3 metric grid per connected client.
    - Title: `"{name} · {state} · {background ? "后台" : "前台"}"`
    - Freshness: `"测量 {age}s 前"` / `"测量 {age}s 前（旧）"` (if `> 5000ms`) / `"等待测量"` + `" · 网络 {metricAge}s 前"` / `" · 等待网络"`
    - 15 labels in exact order:
      `["基础路径", "主机补偿", "计划补偿", "延迟目标", "播放偏差", "播放时间线", "网络 RTT", "网络抖动", "接收缓冲", "丢包率", "基础缓冲", "输出延迟", "硬件校准", "校时 RTT / 误差", "发送 / 丢弃帧"]`

### 8.4 Receive Page
- **Discovery Card**: `"局域网广播"` + `"刷新"` button, hint (`"正在扫描…"` / `"未发现局域网广播"` / `"发现 N 台广播主机"`), discovered host rows (`FriendlyName`, `ip:port`, `"加入"` button), manual input (`"输入主机地址或链接"`) + `"连接"` button (parses `http(s)://host:port/#join=<64-hex>` or bare `host:port`).
- **Playback Panel (`1.2 : 1`, dimmed `0.52` when not listening)**:
  - Left Card: `140×140` cover (`"◉"` fallback), state (`"未连接"` / `"正在连接"` / `"已连接"` / `"正在同步"` / `"正在收听"` / `"已暂停"` / `"正在重连"` / `"连接被拒绝"` / `"广播已结束"` / `"输出设备不可用"`), song title (`"未收听"`), artist, album; `"暂停"`/`"继续"` + `"断开"` buttons; `"硬件校准 (ms)"` (`0...1000`).
  - Right Column:
    - *`"同步指标"` Card*: 2×2 grid (`"延迟目标"`, `"校时 RTT"`, `"输出缓冲"`, `"对齐偏差"`) + sync detail text.
    - *`"主机控制"` Card*: `"上一首"`, `"播放"`/`"暂停"`/`"播放/暂停"`, `"下一首"`, `"静音"`/`"取消静音"`, volume slider (`0...100`) + value (`"—"` / `"静音"` / `"50%"`), feedback line (`""` / `"主机未开启远程控制"` / `lastControlFeedback` for 3s).
- **System Now Playing**: macOS `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` mirrors Windows `ReceiverMediaSession`.

### 8.5 About Page & Menu Bar Tray (`NativeTray.cs`)
- **About Page**: `"宿舍之音 · DormCast"`, `"版本 v<version>"`, `"项目链接"` (`"GitHub 仓库"`, `"全部发行版"`), `"软件更新"` (`"点击检查新版本"` / `"已是最新版本 (v...)"` / `"发现普通更新 v..."` / `"发现重要更新 v..."`, `"检查更新"` button, `"立即更新"` button), `"退出程序"` button.
- **Menu Bar Item (`NSStatusBar`)**:
  - Custom drawn concentric-wave icon (accent `#C9F37F` when broadcasting, muted `#9BA39B` when idle).
  - Tooltip: `"宿舍之音 · 正在广播"` / `"宿舍之音 · 未广播"`.
  - Menu items: `"打开主界面"`, `"停止广播"` (enabled only when broadcasting), separator, `"退出程序"`.
  - Closing window hides to menu bar (`!exiting`), clicking menu bar icon or notification opens window; `"退出程序"` cleanly stops receiver/host and terminates.

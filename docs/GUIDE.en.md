# DormCast user and developer guide

[简体中文](GUIDE.zh-CN.md) · [Home](../README.en.md)

## Installation

**Windows 10 22H2 or Windows 11 x64** — Install `DormCast-0.9.4-Setup-x64.exe` for the current user. The installer is unsigned. Listening alone requires no virtual driver. The bundled official VB-CABLE setup runs only at your request. Interactive uninstall defaults to keeping it. Select **卸载驱动** and confirm **Remove Driver** in the official utility only if other apps no longer need it. Silent uninstall and updates keep the driver.

**macOS 14+ on Apple Silicon** — Open the DMG and drag DormCast into Applications. The build is ad-hoc signed and has no Apple notarization. Allow system audio capture when prompted. The process tap requires macOS 14.2 or later.

### Windows audio setup

The left side uses a native collapsible Windows 11 navigation rail with three pages: **Broadcast**, **Receive**, and **About**. Windows and Android native clients use the native timeline sync engine for tighter sync and stronger background stability; iOS continues using the browser WebRTC receiver. Broadcast and Receive are mutually exclusive—broadcasting locks the Receive page, and receiving locks the Broadcast page.

Synchronized host playback requires a virtual cable to separate the original signal from the delayed physical output. The installer has a dedicated preparation page, and the app also displays steps if no virtual endpoint is detected:

1. Extract `Drivers/VBCABLE_Driver_Pack46.zip`.
2. Right-click `VBCABLE_Setup_x64.exe`, run as administrator and select Install Driver.
3. Reboot as instructed. On first detection, DormCast selects CABLE Input for capture and the default physical speaker for playback; adjust these in Broadcast settings or Advanced Options.

The official package is distributed unchanged. Skip this step if VB-CABLE is already installed.

## Broadcasting and volume

On the **Broadcast** page, everyday settings stay concise with three options: **Broadcast name**, **Output device** (physical speakers/headphones), and **Allow receiver control**. All other controls (capture device, host computer sound, host hardware latency correction, LAN adapter, port, opt-in Tailnet receiving, virtual cable management, device/sync details, and diagnostics export) live inside the collapsible **Advanced Options** expander (collapsed by default). Audio is locked to high-quality 20ms / 256kbps stereo Opus. When capturing a virtual render cable like VB-CABLE, Windows default output is temporarily routed to the virtual cable during broadcast and delayed to your physical speaker when host sound is ON, restoring defaults on stop or recovery. When capturing a Windows input endpoint such as Logitech MIXLINE, DormCast captures it directly without altering Windows default playback devices.

On the **Receive** page, Windows and Android native receivers discover broadcasts automatically via mDNS with the host's friendly room name and join directly with one click—no QR/token verification or saved-room list needed. Manual `host:port` / `http://host:port` entry and QR scanning are also supported. Browser clients (including iOS) scan the QR code or open the full link; the main button controls local listening while the Host Remote Control panel manages play/pause, track navigation, mute, and host volume. Closing the window hides it to the tray; left-click restores it and the context menu stops or exits.

In virtual-cable host playback mode, the Windows default endpoint volume, physical speaker volume and app slider are linked in both directions. Network amplitude follows the shared Windows volume percentage, avoiding excessive attenuation from the dB curve of a particular PC speaker. At 100% it keeps the original amplitude, and mute produces zero. Background listeners follow without JavaScript control messages. A separate unscaled local packet avoids applying the master attenuation twice on the host. Mute is linked too. There is no website volume slider; phone hardware volume remains independent, and this does not equalize acoustic loudness across different speakers. Remote volume changes follow the current playback delay. Direct physical-loopback mode retains normal capture behavior.

Multiple Android devices can join the same room together or one at a time. If a device cannot find the room, refresh its room list. If the room is still missing, select **IPv4** above the QR code on the PC and scan it with that device. Existing listeners can keep playing while the broadcast stays live.

## Persistent links and networking

Each host has a stable `.local` name and random 256-bit join credential. New host names use a one-way digest of the Windows installation identity; phone MAC addresses are not collected. Browser access restrictions and randomized MACs make them unsuitable for this identity. Existing links migrate unchanged. Records are stored in `%LOCALAPPDATA%/DormCast/join-identity.json` and backed up under the current user's `HKCU/Software/DrivingGodJ/DormCast/Identity`. Reinstallation preserves both, and the backup recovers deleted app data. Reinstalling Windows, changing users or deleting both records cannot preserve the same full link.

The `.local` address uses LAN mDNS. Starting in 0.9.1, the publisher directly answers authoritative `A`/`ANY` and QU-flagged queries, encodes non-ASCII room names safely in mDNS TXT records, sends RFC 6762 repeated announcements, and runs an automatic `.local` availability probe on broadcast start. When mDNS is available, the host selects fixed mDNS by default; when multicast is unsupported, UDP 5353 is blocked, or `.local` resolution fails, DormCast automatically switches to IPv4 compatibility and disables (grays out) the fixed mDNS toggle. Changing adapters or IP addresses and restarting re-publishes and re-probes `.local`. For Huawei phones or networks that cannot resolve `.local`, you can also manually choose IPv4 compatibility in the join-method selector: the URL, QR code and copy button all use the literal IPv4 address without hostname resolution. When mDNS is available, both entry points stay active simultaneously, switching the display disconnects nobody, and listeners can mix the two methods in the same broadcast. IPv4 links change when the computer's IP changes, so rescan after changing networks. Keep the same port to preserve the full mDNS URL. Share credential-bearing links only with trusted listeners.

The LAN listener requires the selected private IPv4 address and same-subnet sources. Browser audio uses DTLS-SRTP without external STUN/TURN. HTTP and WebSocket signaling are unencrypted on the LAN. Use trusted networks.

## Tailscale

1. Connect both devices to the same tailnet and allow the host TCP port in your Tailscale policy and firewall. The host still needs a private LAN IPv4 address.
2. Before starting, turn on **启用 Tailnet 跨网接收** in Advanced Options on Windows, or Settings → Network and port on Mac. It is off by default. On Mac, an anonymous `utun` tunnel must have both Tailscale IPv4 and the [Tailscale IPv6 prefix](https://tailscale.com/docs/concepts/ipv6) on the same interface. Refresh after connecting.
3. Start broadcasting and choose **Tailnet** in the sharing panel. Scan with the Android receiver or paste the full link including `#join=` into the Windows, Mac or Android app. Share only with trusted peers. If receiver controls are enabled, joined clients can also control playback. Browser WebRTC and discovery remain LAN-only.

The extra listener binds only the Tailscale IPv4 on the same port. It requires a `100.64.0.0/10` source, an exact IP and port in Host, and a separate credential for the native stream and cover. Selecting another QR code leaves all active listeners connected. Losing a bound network stops the broadcast. Reconnect or turn off Tailnet and restart. DormCast sets up no public mapping or relay. Routing and latency depend on Tailscale.

For LAN issues, check the Windows Private profile, the app's TCP port, WebRTC UDP, autoplay and router client isolation. Administrators can run the bundled `firewall.ps1` to allow the program on Private/LocalSubnet. `-AllowTailnet` additionally restricts TCP to the detected Tailscale interface and IP, selected port and `100.64.0.0/10` sources across profiles. Rerun after an IP change. `-Remove` removes this installation's rules. DormCast does not add rules automatically.

## Synchronization and background playback

The common target ranges from **250ms** to 2000ms. Valid base paths use a nine-sample median, roughly six-second smoothing and a 10ms deadband. The slowest path plus a 60ms margin is rounded up to 50ms target steps. Increasing requires eight seconds of sustained evidence; decreasing requires 60 seconds of stability. Actual playout transitions at no more than 20ms per second, and new listeners measure before becoming audible. Paused, disconnected and uncertain-clock reports cannot raise the target. Connected background devices retain their last valid path estimate.

Expand device details for each path, current/planned sender compensation, executing common target, estimated alignment error, browser timeline, RTT, jitter, buffering, loss, reported output latency, hardware correction, clock RTT/uncertainty and sent/dropped frames. The main card displays the steady target step; the executing target transitions smoothly. Website error text is smoothed while raw telemetry remains available. None of these values is an acoustic measurement.

Phones default to a media-element background output with MediaSession support. Sender compensation continues when page timers stop, but native receiver buffering can still drift, and Bluetooth/hardware delays can be unreported. Returning to the foreground resets clock and timing measurements. iOS and Android can freeze pages or suspend Web Audio; long-term lock-screen/background playback is not guaranteed. Return and tap resume if paused, and check power-saving settings. iOS uses the included icon when added to the home screen without an extra promotional section on the page. A local hardware offset can be saved in website details for background-media or Bluetooth delay.

## Updates

Updates are classified as **Important** or **Normal** via the `importance` field in `update.json` or release-body markers (`[重要更新]`, `【重要更新】`, `<!-- dormcast-importance:important -->`). Silent startup checks show a notification and auto-open the update dialog for **Important** updates, while **Normal** updates surface quietly via a tray notification and an **Update now** button on the **About** page without interrupting active sessions. You can also check manually on the **About** page at any time.

Update checks anonymously read the latest stable GitHub Release in `DrivingGodJ/DormCast`; audio always stays on the LAN. Downloads verify the x64 installer's declared size and SHA-256 digest, removing incomplete files on failure or cancellation. A Windows helper waits for DormCast to exit, re-verifies the file, and launches the installer while preserving settings and identity. Build manifests support `./scripts/build.ps1 -Importance important`.

## Development and publishing

`dotnet run --project tests/DormCast.Checks -c Release -- --volume-gain-check` reads actual loopback audio and compares encoded network/local amplitudes without changing endpoint volume or defaults. If no audio is playing, add `--stimulus` to play about four seconds of a low-amplitude test signal and capture it through WASAPI. `--feature-checks` runs synchronization, identity, volume-boundary and update checks, and `--tailnet-check` validates Tailnet CIDR bounds, per-listener policy isolation and live dual-listener behavior, both without playing a test sound.

If GitHub's anonymous API is rate-limited or temporarily unreachable, the app automatically reads `update.json` from the latest stable Release. It uses the same validated version, fixed repository URL, size and SHA-256 fields, with no personal token. The build generates this document after creating the installer; upload it with every Release.

`src/DormCast/Audio` owns capture, encoding, local playback and volume; `Synchronization` owns delay estimation; `Transport` owns WebRTC scheduling; `Networking` owns HTTP, signaling, mDNS and identity; `Updates` owns GitHub checks; `wwwroot` is the browser client. `src/DormCast.Desktop` contains WinUI and tray code. `scripts` builds/packages and `tests` verifies behavior.

Use .NET SDK 10.0.403 (global.json), the Windows SDK and Inno Setup 7. When not using `.tools`, place dotnet and ISCC on PATH. Before packaging, obtain the unchanged official driver ZIP and place it at `.tools/drivers/VBCABLE_Driver_Pack46.zip`; the script does not download it automatically.

```powershell
./scripts/build.ps1
```

The build runs real system-loopback checks, including a short test sound. Individual checks are `dotnet run --project tests/DormCast.Checks -c Release` and `node tests/sync-math-checks.cjs`. A development PC configured with VB-CABLE can also run `dotnet run --project tests/DormCast.Checks -c Release -- --volume-link-check`, which briefly changes and restores endpoint volume/mute. Installer smoke tests use a distinct AppId to preserve existing installations.

Build a release from a clean commit using `./scripts/build.ps1 -UseGitArchive -IncludeMacOS`. Put the matching Apple Silicon DMG and ZIP from the macOS workflow and the current Android APK in `artifacts` first. The Windows installer is the default. Publish the files listed in `SHA256SUMS.txt` and that checksum file on the public stable Release. The Windows updater checks the tag, installer name and GitHub SHA-256 digest. See [test coverage](TESTING.md) and [third-party notices](../THIRD-PARTY-NOTICES.md).

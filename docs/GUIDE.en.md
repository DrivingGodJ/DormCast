# DormCast user and developer guide

[简体中文](GUIDE.zh-CN.md) · [Home](../README.en.md)

## Installation

**Windows 10 22H2 or Windows 11 x64** — Install `DormCast-0.9.5-Setup-x64.exe` for the current user. The installer is unsigned. Listening alone requires no virtual driver. The bundled official VB-CABLE setup runs only at your request. Interactive uninstall defaults to keeping it. Select **卸载驱动** and confirm **Remove Driver** in the official utility only if other apps no longer need it. Silent uninstall and updates keep the driver.

**macOS 14+ on Apple Silicon** — Open the DMG and drag DormCast into Applications. The build is ad-hoc signed and has no Apple notarization. Allow system audio capture when prompted. The process tap requires macOS 14.2 or later.

**Android** Install `DormCast-Receiver-0.9.5.apk`. Its signing certificate differs from the previous APK. If installation conflicts, note your hardware correction and remove the previous receiver before installing. Uninstalling clears local preferences.

### Desktop layout and Windows audio setup

Windows and Mac use the same **Broadcast**, **Receive** and **About** pages. The broadcast player and on/off button sit to the left of the QR code, with Settings and Advanced Options below. Mac users can open the permissions guide in Advanced Options and check for updates in About. A device can broadcast or receive at any given time.

Synchronized host playback requires a virtual cable to separate the original signal from the delayed physical output. The installer has a dedicated preparation page, and the app also displays steps if no virtual endpoint is detected:

1. Extract `Drivers/VBCABLE_Driver_Pack46.zip`.
2. Right-click `VBCABLE_Setup_x64.exe`, run as administrator and select Install Driver.
3. Reboot as instructed. On first detection, DormCast selects CABLE Input for capture and the default physical speaker for playback; adjust these in Broadcast settings or Advanced Options.

The official package is distributed unchanged. Skip this step if VB-CABLE is already installed.

## Broadcasting and volume

On the **Broadcast** page, everyday settings stay concise with three options: **Broadcast name**, **Output device** (physical speakers/headphones), and **Allow receiver control**. All other controls (capture device, host computer sound, host hardware latency correction, LAN adapter, port, opt-in Tailnet receiving, virtual cable management, device/sync details, and diagnostics export) live inside the collapsible **Advanced Options** expander (collapsed by default). Audio is locked to high-quality 20ms / 256kbps stereo Opus. When capturing a virtual render cable like VB-CABLE, Windows default output is temporarily routed to the virtual cable during broadcast and delayed to your physical speaker when host sound is ON, restoring defaults on stop or recovery. When capturing a Windows input endpoint such as Logitech MIXLINE, DormCast captures it directly without altering Windows default playback devices.

Open **Receive** on Windows or Mac, or the Android home screen. The list refreshes while visible. Select **Join** to enter a room without a key. LAN uses mDNS and cross-network discovery uses Tailnet. If both announce the same host and port, the list prefers LAN. Existing connections stay on their original path. You can also enter `host:port` or a full link. The apps keep no host history and the web player no longer stores credentials in cookies or local storage. Use the complete `#join=` URL in a LAN browser.

In virtual-cable host playback mode, the Windows default endpoint volume, physical speaker volume and app slider are linked in both directions. Network amplitude follows the shared Windows volume percentage, avoiding excessive attenuation from the dB curve of a particular PC speaker. At 100% it keeps the original amplitude, and mute produces zero. Background listeners follow without JavaScript control messages. A separate unscaled local packet avoids applying the master attenuation twice on the host. Mute is linked too. There is no website volume slider; phone hardware volume remains independent, and this does not equalize acoustic loudness across different speakers. Remote volume changes follow the current playback delay. Direct physical-loopback mode retains normal capture behavior.

Multiple Android devices can join the same room together or one at a time. If a device cannot find the room, refresh its room list. If the room is still missing, select **IPv4** above the QR code on the PC and scan it with that device. Existing listeners can keep playing while the broadcast stays live.

## Persistent links and networking

Each host has a stable `.local` name and random 256-bit join credential. New host names use a one-way digest of the Windows installation identity; phone MAC addresses are not collected. Browser access restrictions and randomized MACs make them unsuitable for this identity. Existing links migrate unchanged. Records are stored in `%LOCALAPPDATA%/DormCast/join-identity.json` and backed up under the current user's `HKCU/Software/DrivingGodJ/DormCast/Identity`. Reinstallation preserves both, and the backup recovers deleted app data. Reinstalling Windows, changing users or deleting both records cannot preserve the same full link.

The `.local` address uses LAN mDNS. Starting in 0.9.1, the publisher directly answers authoritative `A`/`ANY` and QU-flagged queries, encodes non-ASCII room names safely in mDNS TXT records, sends RFC 6762 repeated announcements, and runs an automatic `.local` availability probe on broadcast start. When mDNS is available, the host selects fixed mDNS by default; when multicast is unsupported, UDP 5353 is blocked, or `.local` resolution fails, DormCast automatically switches to IPv4 compatibility and disables (grays out) the fixed mDNS toggle. Changing adapters or IP addresses and restarting re-publishes and re-probes `.local`. For Huawei phones or networks that cannot resolve `.local`, you can also manually choose IPv4 compatibility in the join-method selector: the URL, QR code and copy button all use the literal IPv4 address without hostname resolution. When mDNS is available, both entry points stay active simultaneously, switching the display disconnects nobody, and listeners can mix the two methods in the same broadcast. IPv4 links change when the computer's IP changes, so rescan after changing networks. Keep the same port to preserve the full mDNS URL. Share credential-bearing links only with trusted listeners.

The LAN listener requires the selected private IPv4 address and same-subnet sources. Browser audio uses DTLS-SRTP without external STUN/TURN. HTTP and WebSocket signaling are unencrypted on the LAN. Use trusted networks.

## Tailscale

1. Connect both devices to the same tailnet. The host still needs a private LAN IPv4 address. On Mac a `utun` interface needs both a Tailscale IPv4 address and the [Tailscale IPv6 prefix](https://tailscale.com/docs/concepts/ipv6).
2. Before starting a broadcast on Windows or Mac, refresh the adapters under **Broadcast → Advanced Options** and enable **Tailnet**. This is off by default. **Any device with access to the broadcast port over Tailscale can join.** Limit access to trusted peers in your Tailscale policy. Turn off receiver controls to prevent changes to playback and volume.
3. Select a live room in the Windows, Mac or Android app. For a browser, choose **Tailnet** on the host and open the link or scan the QR code, for example `http://100.90.80.70:8080/`. Tap Listen if autoplay is blocked. Switching QR codes keeps both endpoints active.

**If a room is missing**, check that the host can run [Tailscale CLI](https://tailscale.com/docs/reference/tailscale-cli?tab=macos) `tailscale status --json` and that the receiver accepts UDP 41642 from the host. The host reads online peers visible to the local daemon about every 15 seconds and announces the room name, ID and port every 3 seconds without a join key. The app listens while discovery is visible and expires stale rooms. Inbound restrictions, sleep, access rules and firewalls can interrupt discovery. You can enter the Tailscale IP and port directly.

**If a room appears but will not connect**, allow the receiver to reach the host TCP port (8080 by default). Browser WebRTC also needs dynamic UDP ports on the host. Native timeline playback works over TCP when UDP is restricted. The extra listener binds to the Tailscale IPv4 address and verifies the `100.64.0.0/10` source, Host and port. Browser signaling requires a matching origin. Older full Tailnet links remain valid. Tailscale determines routing and latency. DormCast creates no public port mapping.

Windows administrators can run `.\firewall.ps1 -AllowTailnet` in the installation folder. This adds LAN Private/LocalSubnet rules plus inbound TCP and UDP limited to DormCast, the detected Tailscale adapter and address, and `100.64.0.0/10` sources. Pass `-Port NUMBER` for a custom port. Check both endpoints and rerun after an address change. Use `-Remove` to remove this installation’s rules. The app never changes firewall rules automatically. For LAN problems check Wi-Fi, UDP 5353, the Private profile and router isolation.

## Synchronization and background playback

The common target ranges from **250ms** to 2000ms. Valid base paths use a nine-sample median, roughly six-second smoothing and a 10ms deadband. The slowest path plus a 60ms margin is rounded up to 50ms target steps. Increasing requires eight seconds of sustained evidence; decreasing requires 60 seconds of stability. Actual playout transitions at no more than 20ms per second, and new listeners measure before becoming audible. Paused, disconnected and uncertain-clock reports cannot raise the target. Connected background devices retain their last valid path estimate.

Expand device details for each path, current/planned sender compensation, executing common target, estimated alignment error, browser timeline, RTT, jitter, buffering, loss, reported output latency, hardware correction, clock RTT/uncertainty and sent/dropped frames. The main card displays the steady target step; the executing target transitions smoothly. Website error text is smoothed while raw telemetry remains available. None of these values is an acoustic measurement.

Phones default to a media-element background output with MediaSession support. Sender compensation continues when page timers stop, but native receiver buffering can still drift, and Bluetooth/hardware delays can be unreported. Returning to the foreground resets clock and timing measurements. iOS and Android can freeze pages or suspend Web Audio; long-term lock-screen/background playback is not guaranteed. Return and tap resume if paused, and check power-saving settings. iOS uses the included icon when added to the home screen without an extra promotional section on the page. A local hardware offset can be saved in website details for background-media or Bluetooth delay.

## Updates

Updates are classified as **Important** or **Normal** via the `importance` field in `update.json` or release-body markers (`[重要更新]`, `【重要更新】`, `<!-- dormcast-importance:important -->`). Silent startup checks show a notification and auto-open the update dialog for **Important** updates, while **Normal** updates surface quietly via a tray notification and an **Update now** button on the **About** page without interrupting active sessions. You can also check manually on the **About** page at any time.

Update checks anonymously read the latest stable GitHub Release in `DrivingGodJ/DormCast`. Audio is never sent to the updater. Downloads verify the x64 installer's declared size and SHA-256 digest, removing incomplete files on failure or cancellation. A Windows helper waits for DormCast to exit, re-verifies the file, and launches the installer while preserving settings and identity. Build manifests support `./scripts/build.ps1 -Importance important`.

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

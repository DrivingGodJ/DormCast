<p align="right">
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

<p align="center">
  <img src="docs/assets/hero-banner.svg" alt="DormCast — Broadcast Windows system audio to every LAN browser in sync" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/DrivingGodJ/DormCast/releases/latest">
    <img src="https://img.shields.io/github/v/release/DrivingGodJ/DormCast?style=for-the-badge&color=c9f37f&labelColor=18221b&label=Release" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/Windows-10%2022H2%20%2F%2011%20x64-18221b?style=for-the-badge&labelColor=101612&color=2d4233" alt="Windows 10/11 x64" />
  <img src="https://img.shields.io/badge/macOS-14%2B%20arm64%20%C2%B7%20Liquid%20Glass-18221b?style=for-the-badge&labelColor=101612&color=2d4233" alt="macOS 14+ arm64 Liquid Glass" />
  <img src="https://img.shields.io/badge/Audio-48kHz%20Opus%20%2F%20WebRTC-18221b?style=for-the-badge&labelColor=101612&color=2d4233" alt="48kHz Opus WebRTC" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-MIT-c9f37f?style=for-the-badge&labelColor=18221b" alt="MIT License" />
  </a>
</p>

<p align="center">
  <a href="https://github.com/DrivingGodJ/DormCast/releases/latest"><strong>⬇️ Download Windows / macOS</strong></a>
  &nbsp;·&nbsp;
  <a href="docs/GUIDE.en.md"><strong>📖 User Guide</strong></a>
  &nbsp;·&nbsp;
  <a href="docs/architecture.md"><strong>⚙️ Architecture (ZH)</strong></a>
  &nbsp;·&nbsp;
  <a href="docs/TESTING.md"><strong>🧪 Testing &amp; Limits</strong></a>
</p>

---

> **Why DormCast?** One night our dorm wanted to listen to music together—setting up speakers was a hassle, and wearing separate headphones felt isolating. So we built DormCast to broadcast live Windows system audio across the local network, turning everyone's phones, tablets, and laptops into one synchronized speaker through an ordinary browser.

**Listen in a browser on your LAN. Enable [Tailnet](docs/GUIDE.en.md#tailscale) to share the web player across networks. Windows, Mac and Android receivers discover live rooms and join with one tap.**

---

## Interface & Live Sync Preview

<p align="center">
  <img src="docs/assets/ui-showcase.svg" alt="DormCast WinUI 3 Desktop Host and Web Receiver UI Showcase" width="100%" />
</p>

---

## Key Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🔊 Broadcast All Windows System Audio</h3>
      <p>Captures live Windows audio loopback—music, videos, games, or browser tabs. The native <strong>WinUI 3</strong> translucent host shows album art, artist, and title via SMTC, and keeps broadcasting from the system tray when closed.</p>
    </td>
    <td width="50%" valign="top">
      <h3>📱 Scan to Join · Dual Entry Points</h3>
      <p>Listeners scan a QR code or bookmark a persistent <code>.local</code> mDNS join link—no app or sign-in needed. Switch URL and QR display to <strong>IPv4 compatibility</strong> for devices (such as some Huawei phones) that cannot resolve mDNS; both entry points stay active simultaneously.</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🎛️ Host &amp; Browser Remote Control (v0.6)</h3>
      <p>In virtual-cable synced mode, Windows volume keys, the desktop slider, and the browser remote panel stay bi-directionally synced—controlling <strong>play/pause, previous/next track, mute, and shared host/broadcast volume</strong> (can be toggled in Sync Settings). Each phone still controls its own hardware volume.</p>
    </td>
    <td width="50%" valign="top">
      <h3>🎨 Cover-Adaptive Web Theme &amp; Native Polish</h3>
      <p>The desktop window follows Windows light/dark theme and accent color; the web receiver <strong>dynamically adapts its theme palette to the current album cover's dominant color</strong> (falling back to the default forest-lime theme when no artwork is available). Includes iOS home-screen icon, silent background startup update checks (notifying only when a newer release exists), and manual SHA-256 verified GitHub updates.</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>⏱️ Steadier Shared Timeline</h3>
      <p>Streams <strong>48kHz stereo Opus over WebRTC</strong>. The common delay target starts at <code>250ms</code>, adjusts in <code>50ms</code> steps after observation, and automatically reduces after 60 seconds of stability. Send compensation runs on the host even when mobile browsers throttle background timers.</p>
    </td>
    <td width="50%" valign="top">
      <h3>📊 Per-Device Real-Time Diagnostics</h3>
      <p>Expand device diagnostics on the host to inspect base-path latency, current and planned compensation, estimated alignment error, RTT, jitter, buffering, packet loss, and measurement freshness per listener.</p>
    </td>
  </tr>
</table>

---

## Audio Pipeline & Shared Timeline

<p align="center">
  <img src="docs/assets/sync-architecture.svg" alt="DormCast Audio Pipeline and Host Compensation Visualization" width="100%" />
</p>

> [!NOTE]
> **Known Boundaries**: Delay targets and alignment errors are software estimates; acoustic verification across multiple physical devices is still outstanding. Browser and iOS power policies may suspend background tabs, and Bluetooth output can add unreported hardware delay (configurable per-device as an extra hardware offset in the web details drawer).

---

## Quick Start

1. **Install DormCast**
   Download the Windows x64 installer or the Apple Silicon DMG from [Releases](https://github.com/DrivingGodJ/DormCast/releases/latest). On Windows, the installer includes .NET, WinUI and the original VB-CABLE archive. For synchronized system audio, follow the one-time driver guide. Uninstalling DormCast offers to keep the driver by default. On Mac, move DormCast to Applications and grant system audio capture access.
2. **Pick your physical output device (virtual cable auto-selected)**
   Open DormCast and simply select your physical speakers or headphones; the virtual audio cable is selected automatically. If no virtual cable is detected, broadcasting is blocked and an installation guide is shown.
3. **Start broadcasting & scan to listen**
   Click **Start Broadcast**. Connect other devices to the same Wi-Fi, scan the QR code, and tap Listen if browser autoplay is blocked.

<details>
<summary><strong>📌 Persistent Join Identity &amp; LAN Security Boundaries</strong></summary>

- **Persistent Identity**: Each host derives a stable `.local` hostname and random 256-bit join key, backed up in both `%LOCALAPPDATA%/DormCast/join-identity.json` and `HKCU/Software/DrivingGodJ/DormCast/Identity`. Normal reinstallation or clearing app data preserves the link; reinstalling Windows, changing users, or removing both records generates a new join link.
- **IPv4 Fallback**: Networks or devices that do not support `.local` mDNS resolution can switch the host display to **IPv4 Compatibility** without disconnecting existing listeners.
- **LAN by default.** The server binds the selected private IPv4 address and checks the source subnet. Browser audio uses DTLS-SRTP without external STUN/TURN.
- **Optional Tailnet access.** Enable Tailnet in Broadcast → Advanced Options on Windows or Mac. Any device that can reach the broadcast port over Tailscale can listen. Restrict access in your Tailscale policy and turn off receiver controls when needed. The room list prefers LAN when both paths are available. [Setup guide](docs/GUIDE.en.md#tailscale)

</details>

---

## Documentation & Source

| Document | Overview |
| :--- | :--- |
| [User &amp; Developer Guide](docs/GUIDE.en.md) | Driver setup, linked volume, background playback, firewall rules, updates, and local builds |
| [Technical Architecture (Chinese)](docs/architecture.md) | WASAPI Loopback, Opus encoding, HostMonitor, shared timeline math, and network boundaries |
| [Test Results &amp; Limits](docs/TESTING.md) | Automated checks, observed measurements, and hardware caveats |
| [Acoustic Measurement Procedure (Chinese)](docs/measurement.md) | Cross-device physical acoustic latency verification protocol |
| [Reference Projects (Chinese)](docs/reference-projects.md) · [Third-Party Notices](THIRD-PARTY-NOTICES.md) | Upstream libraries, regional license terms, and driver notices |

---

## License

DormCast's own code is released under the [MIT License](LICENSE). Third-party dependencies and the bundled driver retain their respective licenses—note that SIPSorcery's license includes additional geographic restrictions, and the unchanged official VB-CABLE package must be installed manually by the user. See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

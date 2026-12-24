<a id="readme-top"></a>

<div align="center">

<img src="resources/logo/sidescreen-icon.png" alt="Side Screen" width="128"/>

<h1>Side Screen</h1>

<p><em>Turn your Android tablet into a second display for macOS — USB-C or wireless over WiFi</em></p>

<p>
  <img src="https://img.shields.io/github/v/release/tranvuongquocdat/SideScreen?style=for-the-badge&label=version&color=blue" alt="Version">
  <a href="https://github.com/tranvuongquocdat/SideScreen/blob/main/LICENSE">
    <img src="https://img.shields.io/github/license/tranvuongquocdat/SideScreen?style=for-the-badge&color=34C759" alt="License">
  </a>
  <a href="https://github.com/tranvuongquocdat/SideScreen/stargazers">
    <img src="https://img.shields.io/github/stars/tranvuongquocdat/SideScreen?style=for-the-badge&color=FF9500" alt="Stars">
  </a>
  <a href="https://github.com/tranvuongquocdat/SideScreen/releases">
    <img src="https://img.shields.io/github/downloads/tranvuongquocdat/SideScreen/total?style=for-the-badge&color=8E44AD&label=downloads" alt="Downloads">
  </a>
</p>

![Swift](https://img.shields.io/badge/Swift-FA7343?style=for-the-badge&logo=swift&logoColor=white)
![Kotlin](https://img.shields.io/badge/Kotlin-7F52FF?style=for-the-badge&logo=kotlin&logoColor=white)
![macOS](https://img.shields.io/badge/macOS_13+-000000?style=for-the-badge&logo=apple&logoColor=white)
![Android](https://img.shields.io/badge/Android_8+-3DDC84?style=for-the-badge&logo=android&logoColor=white)
![Universal Binary](https://img.shields.io/badge/Universal_Binary-Apple_Silicon_+_Intel-000000?style=for-the-badge&logo=apple&logoColor=white)

</div>

---

<div align="center">
  <img src="resources/screenshots/hero_screenshot.jpeg" alt="Side Screen — Mac + Android tablet as second display" width="800"/>
</div>

---

## About

Side Screen brings true second-display functionality to your Android tablet — over USB-C cable for the lowest latency, or wirelessly over WiFi after a one-time QR pair. Something macOS doesn't natively support either way.

While Apple's Sidecar only works with iPads, millions of Android tablets sit unused as potential workstations. Side Screen bridges that gap with hardware-accelerated H.265 streaming, sub-16ms pipeline latency on USB, and full touch input — making your tablet feel like a real monitor, not a laggy mirror.

Built entirely open-source, Side Screen is designed to be fast, lightweight, and seamlessly integrated.

For full details, features, and documentation, please visit **[sidescreen.dev](https://sidescreen.dev)**

<p align="right"><a href="#readme-top">↑ Back to top</a></p>

---

## Features

### USB-C or Wireless

Two ways to connect, same picture quality. **USB-C** plugs in the cable for the lowest possible latency — adb-reverse port forwarding is set up automatically. **Wireless** lets you scan a QR code from the Mac once and reconnect over WiFi (5 GHz strongly recommended). On reconnect, BLE discovery can securely refresh a changed Mac IP before the existing WiFi stream starts. The auth token is generated locally and stays on your devices; reset it any time to revoke access. See [BLE discovery and Wi-Fi streaming](BLE_DISCOVERY.md) for the wire format and security model.

### Virtual Display

Create up to four independent virtual displays on your Mac. Drag different windows to each tablet like separate monitors. Set **Virtual Displays** in the top bar, then choose **USB** or **Wireless** separately for each display in **Display Connections** below. The default is one display. You can mix connection types; changing an additional display's mode restarts only that display's stream. Changing the count or Display 1's mode reconnects all streams.

The Mac settings sections can be collapsed with the system disclosure control. On macOS 26 and later, their surfaces use SwiftUI Liquid Glass; older macOS versions use the standard settings background.

<div align="center">
  <img src="resources/screenshots/feature_virtual_display.png" alt="Virtual Display in macOS Display Preferences" width="600"/>
</div>

### Ultra-Low Latency

Hardware-accelerated H.265 encoding on Mac and decoding on Android. Async pipeline architecture delivers frames in under 30ms.

<div align="center">
  <img src="resources/screenshots/android_performance.png" alt="Low Latency Streaming with Stats Overlay" width="700"/>
</div>

### Touch Support

Use your tablet's touchscreen to interact with macOS. Touch prediction compensates for network latency, making taps and drags feel natural.

### HiDPI (Retina) Support

Enable HiDPI mode to render at 2× resolution internally — text and icons are sharp at any logical resolution, just like a MacBook Retina display. Perfect for users with 2K/4K tablets who want a readable workspace without sacrificing sharpness.

### Gaming Mode

Enable Gaming Boost for optimized settings: 1 Gbps bitrate, ultra-low latency encoding, 120 FPS.

### Customizable

Configure resolution (up to 4K/8K), frame rate (30–120 FPS), bitrate (20–5000 Mbps), and quality presets from the Mac app.

<div align="center">
  <img src="resources/screenshots/mac_settings_1.png" alt="macOS Settings — Display & FPS" height="500"/>
  &nbsp;&nbsp;
  <img src="resources/screenshots/mac_settings_2.png" alt="macOS Settings — Streaming & Status" height="500"/>
  &nbsp;&nbsp;
  <img src="resources/screenshots/android_settings.png" alt="Android — Connection Screen" height="500"/>
</div>

### Headless / portable Mac (new in 0.11.0)

Run a Mac with no display of its own — a Mac Studio or Mini on the go, or a laptop in clamshell — using the tablet as its only screen. Enable Launch at Login and Auto-start streaming, and the Mac boots straight into serving the tablet, with nothing to press on the Mac.

<p align="right"><a href="#readme-top">↑ Back to top</a></p>

---

## Requirements

| | macOS Host | Android Client |
|---|---|---|
| **OS** | macOS 13 (Ventura)+ | Android 8.0 (API 26)+ |
| **Hardware** | Apple Silicon or Intel | H.265 hardware decoder |
| **USB mode** | USB-C port + `adb` (`brew install android-platform-tools`) | USB-C cable + USB Debugging enabled |
| **Wireless mode** | Same WiFi network as the tablet (5 GHz recommended) | Camera (for QR scan) + Google Play Services (for ML Kit barcode) |

---

## Installation

Download the latest release from [**GitHub Releases**](https://github.com/tranvuongquocdat/SideScreen/releases):

- **macOS**: Download `.dmg`, open it, drag Side Screen to Applications
- **Android**: Download `.apk`, install on your tablet (enable "Unknown sources" if needed). Port forwarding is handled automatically by the Mac app.

> **⚠️ macOS Gatekeeper**
> If macOS says the app is "damaged", open Terminal and run:
> ```bash
> sudo xattr -cr /Applications/SideScreen.app
> ```
> Then open the app again. This is needed because the app is not notarized with an Apple Developer certificate.

> **⚠️ ADB Required**
> The Mac app needs `adb` to communicate with your Android device. If the app doesn't show "Running" after launch, you likely need to install ADB:
>
> 1. Install Homebrew (if you don't have it):
>    ```bash
>    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
>    ```
> 2. Install ADB:
>    ```bash
>    brew install --cask android-platform-tools
>    ```

<details>
<summary><strong>Build from source (for developers)</strong></summary>

```bash
git clone https://github.com/tranvuongquocdat/SideScreen.git
cd SideScreen

# macOS
cd MacHost && swift build -c release

# Android
cd AndroidClient && ./gradlew assembleDebug
```
</details>

---

## Usage

### USB mode (default — lowest latency)

1. Connect tablet to Mac via **USB-C**
2. Launch **Side Screen** on Mac (runs in menu bar — port forwarding is set up automatically)
3. Open **Side Screen** on tablet → keep on the **USB** tab → tap **Connect**
4. Done — drag windows to your new display

For multiple tablets, choose the display count on the Mac and set the intended displays to USB. The app shows a distinct port for each display. Enter that port in each Android tablet's USB host/port field before tapping **Connect**. With the default base port, Display 1 uses `54321`, Display 2 uses `54325`, Display 3 uses `54329`, and Display 4 uses `54333`. The Mac configures ADB reverse for each USB display's video and control ports on every detected USB device.

### Wireless mode (new in 0.8.0 — no cable)

1. Launch **Side Screen** on Mac → set the display to **Wireless** in **Display Connections** → start the server. Allow Local Network access if macOS asks.
2. Open **Side Screen** on Android → switch to **Wireless**. **Macs on your network** keeps searching the LAN while the pairing page is in the foreground. Select a Mac/display, then choose **Enter 6-digit pairing code** or **Scan QR Code**. On iOS, select the Mac in **區網內的 Mac** and choose the same pairing method. No IP address or port needs to be entered.
3. The tablet remembers the Mac. On subsequent launches, tap **Reconnect**. Android uses Bluetooth LE to find the paired Mac's current IP address, then connects over Wi-Fi. If Bluetooth is unavailable, permission is declined, or discovery times out, it uses the saved address.

For code pairing, open the corresponding display's Mac **Wireless** settings and click **Generate New Code**. Enter the six digits on Android or iOS. Codes expire after two minutes, allow at most five exchange attempts (including abandoned exchanges), and are consumed on successful pairing. Generating another code, stopping the server, or resetting the pairing token invalidates pending exchanges. Each device needs a newly generated code; QR pairing remains available and does not require a code or change existing pairings.

Code pairing uses SRP-6a with the fixed RFC 5054 2048-bit group and SHA-256, mutual transcript-bound proofs, and an AES-GCM encrypted grant. The six digits and permanent token are never sent in plaintext by this pairing exchange. The grant also authenticates the Mac's actual local endpoint; clients use that address for subsequent streaming instead of trusting the discovery address. Apple clients share `Shared/PairingKit` and the pinned `swift-srp` library; Android uses the same protocol with platform integer/cryptography primitives. Shared Python-derived vectors check SRP/HKDF/proof interoperability, including Android decryption of an Apple-generated grant. The bounded pairing listener uses each wireless display's stream port + 3, advertised as `cp` in the existing DNS-SD TXT record. It is separate from the active streaming session. The existing video transport's encryption properties are unchanged.

First-use LAN search uses Bonjour/DNS-SD (`_sidescreen-lan._tcp.`) and does not need Bluetooth. Each active wireless display advertises its actual streaming port with the Mac name, display number and a public pairing fingerprint; the secret token is never advertised. QR scans must match the selected Mac/display and use the QR's authorized connection address; code pairing verifies that the encrypted grant matches the selected fingerprint and display port. Discovery stops in the background, on leaving the Wireless tab, or when connecting. The page keeps **Saved Macs** and **Nearby available devices** visible, including after pairing. Pairing another Mac preserves earlier credentials. Wide screens use independent left/right scroll columns; narrow screens and larger accessibility text use a single column. Use **Search again** to refresh. If a guest network or router blocks multicast discovery, **Scan QR Code** and manual connection remain available. Older hosts without code pairing continue to offer QR pairing.

For subsequent BLE reconnection, keep Bluetooth enabled on both devices and grant Android's Nearby devices permission (location permission on Android 11 and earlier). Both devices still need a reachable Wi-Fi network. The saved display port is preserved during BLE discovery so a tablet reconnects to its own display; after changing that port on the Mac, scan that display's QR again.

For multiple tablets, choose the display count on the Mac, then set the desired displays to Wireless in **Display Connections**. If several displays are wireless, select each one above the QR code and scan a different code on each tablet. Every QR code contains that display's own port; each tablet then connects to an independent stream.

Wireless mode requires both devices to be on the same WiFi network. **5 GHz is strongly recommended** — 2.4 GHz can introduce noticeable jitter on dynamic content. If you need to revoke access, click **Reset Token (forget all)** on the Mac and re-pair each tablet.

### iOS client (Wi-Fi)

An iPhone/iPad client is available in [`iOSClient`](iOSClient/README.md) for iOS 17+. Build it with Xcode, start the Mac host in Wireless mode, then select it on the LAN and enter a one-time pairing code, or scan its QR. The iOS client uses the existing authenticated video and touch protocol; see its README for setup and current transport limits.

USB mode remains the lowest-latency option for drawing or fast-paced gaming. Wireless adds 10–50 ms depending on WiFi quality.

### Sidecar comparison lab (read-only)

The portable [Sidecar comparison lab](scripts/sidecar-lab/README.txt) includes an offline visual workload, a macOS interface-counter collector, and a manual high-speed-camera frame analyzer. Copy `scripts/sidecar-lab` to the test Mac; Python 3.8+ is required, with no third-party packages or new app builds. It never changes SideScreen's rendering resolution, FPS, bitrate, or networking settings. Sidecar is a reference, not a replacement for SideScreen's configurable rendering pipeline. Aggregate interface traffic is not proof of a Sidecar-specific path, and camera measurements are relative visible delay rather than pure network latency. See the guide for repeatable trials, privacy boundaries, and interpretation.

### Headless mode (new in 0.11.0 — no Mac interaction)

In Settings → Startup, turn on **Launch at Login** and **Auto-start streaming on launch**, then pick the **Startup mode for Display 1** (USB or Wireless). Other displays keep their saved connection modes. On your next login the server starts automatically — just open Side Screen on each tablet and tap Connect (USB) or Reconnect (Wireless).

First-time setup still needs a screen once to grant Screen Recording permission; after that the Mac runs fully headless. For wireless headless use, give the Mac a static IP or DHCP reservation, and consider enabling macOS Screen Sharing as a fallback way in.

---

## Configuration

| Setting | Options | Default |
|---------|---------|---------|
| Resolution | 720p to 8K, 30+ presets + custom | 1920x1200 |
| Frame Rate | 30, 60, 90, 120 FPS | 120 |
| Bitrate | 20–5000 Mbps | 1000 Mbps |
| Quality | Ultra Low, Low, Medium, High | Ultra Low |
| HiDPI (Retina) | On/Off | Off |
| Gaming Boost | On/Off (1 Gbps, 120 Hz) | Off |
| Touch Input | On/Off | On |

---

## Troubleshooting

<details>
<summary><strong>"SideScreen is damaged" on macOS</strong></summary>

This happens because the app is not notarized by Apple. Run this command to fix it:
```bash
sudo xattr -cr /Applications/SideScreen.app
```
Then open the app again.
</details>

<details>
<summary><strong>"Connection refused" on Android</strong></summary>

The Mac app sets up `adb reverse` automatically when streaming starts. If it still fails, make sure `adb` is installed (via Android SDK or Homebrew: `brew install android-platform-tools`) and your device has USB debugging enabled.
</details>

<details>
<summary><strong>High latency or stuttering</strong></summary>

- Lower resolution or frame rate
- Ensure H.265 hardware codec support on your device
- For USB mode, use a high-quality USB-C cable (not charge-only)
- For wireless mode, ensure both devices are on **5 GHz WiFi**, not 2.4 GHz; reduce refresh rate to 60 Hz if jitter persists
- Regular stutter about twice a second while wireless Sidecar or AirDrop is active: the Mac leaves the router's channel to serve them. Set the router's 5 GHz radio to a fixed channel **149** and make sure the Mac joins that radio (hold Option and click the Wi-Fi menu icon to see its channel). In one test in Taiwan this took pauses over 80 ms from 40 to 0 in 25 seconds, while channels 44 and 161 did not help. Where Apple devices prefer channel 44, as reported for the EU, try that instead
</details>

<details>
<summary><strong>Wireless: "Couldn't reach Mac" / connection times out</strong></summary>

- Both devices must be on the same WiFi network (and same subnet — some mesh routers isolate "guest" devices)
- Click **Start** on the Mac before scanning the QR — the listener only binds when the server is running
- If the Mac changes WiFi or its LAN IP, scan a fresh QR (the cached one points to the old address)
- macOS may prompt for **Local Network** permission on first wireless toggle — grant it; without it, LAN inbound is silently dropped
</details>

<details>
<summary><strong>Wireless: "Re-pair required" after restart / reinstall</strong></summary>

The Mac's auth token resets when you click **Reset Token (forget all)** or reinstall the app. Tap **Scan QR Code** on the Android client and scan the new QR shown on the Mac.
</details>

<details>
<summary><strong>Virtual display not appearing</strong></summary>

Grant Screen Recording permission: **System Preferences → Privacy & Security → Screen Recording → Enable Side Screen**
</details>

---

## Contributing

Contributions are welcome!

- ⭐ **Star** this repo to help others discover it
- 🐛 **Report bugs** via [Issues](https://github.com/tranvuongquocdat/SideScreen/issues)
- 💡 **Suggest features** via [Issues](https://github.com/tranvuongquocdat/SideScreen/issues)
- 🔧 **Submit PRs** — see [CONTRIBUTING.md](CONTRIBUTING.md)

---

## Support

If Side Screen is useful to you, consider supporting development:

<div align="center">

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/tranvuongqk)
[![GitHub Sponsors](https://img.shields.io/badge/GitHub%20Sponsors-EA4AAA?style=for-the-badge&logo=github-sponsors&logoColor=white)](https://github.com/sponsors/tranvuongquocdat)
[![VietQR](https://img.shields.io/badge/Vietnam-VietQR-DA251D?style=for-the-badge&logoColor=white)](https://sidescreen.dev/donate.html)

</div>

🇻🇳 Vietnamese users — scan VietQR for a local bank transfer (no international fees) at [sidescreen.dev/donate](https://sidescreen.dev/donate.html).

---

## License

[MIT License](LICENSE) — free for personal and commercial use.

---

<div align="center">

Made with ❤️ by **Tran Vuong Quoc Dat**

[Report Bug](https://github.com/tranvuongquocdat/SideScreen/issues) · [Request Feature](https://github.com/tranvuongquocdat/SideScreen/issues) · [Discussions](https://github.com/tranvuongquocdat/SideScreen/discussions)

</div>

### Shadow restoration and local USB bridge

`Shadow Detail > Shadow Lift` now performs GPU weak-edge deblocking and a
small bilateral filter on dark luma/chroma before the existing lift curve.
Strong edges, black, and highlights are protected; filtering is conservative
and cannot recover detail already lost in source compression. At zero the
entire effect is bypassed. No temporal frames are buffered. Metal failure
falls back to tone mapping only, rather than putting a slow CPU filter on the
live stream. The CPU implementation is a numerical reference for tests.

The bilateral weighting follows Tomasi and Manduchi,
[Bilateral Filtering for Gray and Color Images (ICCV 1998)](https://users.cs.duke.edu/~tomasi/papers/tomasi/tomasiIccv98.pdf).
Weak-step detection is a custom, grid-independent heuristic, not a codec
in-loop filter. Scratch textures are reused and output remains limited-range
NV12 with the existing sRGB transfer metadata.

When starting or recovering a USB display, SideScreen checks the local ADB
server at `127.0.0.1:5037`. If it is missing, the app finds an installed `adb`
in standard Homebrew/Android SDK locations (or an absolute PATH entry) and
runs `start-server` with the native USB backend. It then configures reverse
forwarding through the in-process smart-socket client. A working server is
reused without restarting it. Failed attempts have a 15-second retry delay
and the startup command has a five-second timeout. Wireless-only sessions
never start or probe ADB.

Android platform-tools must still be installed. SideScreen does not download
tools or accept the Android device's USB-debugging authorization for you.
The app and its child process use `/private/tmp` as their working directory
instead of inheriting a repository location on a removable volume. Automatic
ADB lookup skips `/Volumes`, network mounts, Desktop/Documents/Downloads, and
symlinks leading to those locations before checking executability. Install
platform-tools on the internal disk if the existing SDK is on an external disk.
Screen streaming does not require removable-volume access. Install and launch
the app from `/Applications`; a copy launched directly from an external disk
still needs to load its own executable and resources there. The normal macOS
permissions for the executable and Android authorization still apply.

If the ADB server itself crashes after USB reconnects, inspect the macOS
`adb-*.ips` report in `~/Library/Logs/DiagnosticReports`. A crash in
`libusb_open` can be avoided by using ADB's native USB backend. Run
`bash scripts/start-adb-native.sh` from this repository before USB streaming;
the script reuses an already native server or restarts a libusb server, and
prints the connected devices. Use the same `adb` binary in other terminal
tools to avoid a different platform-tools version restarting the server.
SideScreen restores its reverse forwarding after the server restarts.

### Multi-display GPU work and idle-to-motion regression checks

Each display now waits for an admitted receiver before starting capture. On
disconnect it stops capture, cached-frame timers and new encoder submissions,
while retaining the virtual desktop and its window positions. Reconnection
restarts capture with a keyframe; this lifecycle is separate from content idle.
Already submitted hardware work may finish after disconnect. WindowServer may
still spend GPU time compositing retained virtual desktops.

Connected static streams keep the existing warm cadence (15 FPS at a 60 FPS
target, 30 FPS at 120 FPS). Real capture frames bypass the keepalive timer.
Input reserves up to 100 ms for fresh pixels by suppressing **duplicates only**;
fresh frames are never delayed by that grace period. Pending real frames take
priority, and keepalives do not enter an already-busy encoder. Neither capture
nor the encoder is rebuilt when content changes between static and moving.

Conversion and shadow restoration reuse one processed result per encoder for
an explicitly identified captured frame. New capture revisions or shadow-lift
changes invalidate it; pixel-buffer addresses alone are never cache keys.
This avoids repeating GPU effects for static keepalives and refinement frames,
without changing resolution, color processing, bitrate or the target frame rate.

Before treating this as a measured performance improvement, compare old and new
builds on the target Mac with identical settings:

1. Create one, then several virtual displays with no receivers. Verify no
   continuing capture/encoder output; connect each and verify a first keyframe.
2. Disconnect/reconnect, including during system sleep/wake and a pending
   connection. Check retained window positions, current pixels and no black
   screen. Also test graceful client close and USB removal.
3. With all receivers connected, hold static content for 2, 15 and 60 seconds,
   then move a Mac window/cursor, inject tablet input, and start animation without
   input. Repeat at least 30 transitions per build at both 60 and 120 FPS.
4. Compare visible first-motion latency with the same camera method, reporting
   median, P95 and worst case; host `First real frame after input` logs cover
   input-to-capture only, not tablet display latency. Investigate any systematic
   regression (especially P95 beyond one target frame interval) before reducing
   warm-idle FPS. Check both 8/10-bit and shadow restoration enabled/disabled.
5. Record 30-second GPU activity/power samples for disconnected, static and
   moving cases separately. Do not compare different screen counts, render
   sizes, FPS, content or shadow settings as evidence of an optimization.


### Mission Control 串流分段診斷

Mac 的 `/tmp/sidescreen.log` 以 `port=54321`（桌面 1）、`port=54325`（桌面 2）區分 Capture、Encoder、Pipeline 與 Timing 記錄。Timing 約每秒有事件時彙整一次，提供各項平均／最大耗時及樣本數；不同欄位樣本數可能不同，無事件時不輸出。

- `captureQueueWaitMs`：新擷取幀進入待編碼槽至取出的時間，不含 ScreenCaptureKit 內部時間。
- `sessionLockWaitMs`：等待編碼 session 鎖的時間。
- `preprocessMs`：格式轉換、暗部處理或快取命中路徑的耗時，包含這些操作的等待。
- `vtSubmitCallMs`：VideoToolbox 提交 API 本身耗時。
- `vtCallbackMs`：呼叫提交 API 前至輸出回呼的時間，包含提交時間、排隊與編碼，不能視為純硬體編碼時間，也不能與提交耗時相加。
- `avgPreprocessToCallback`：原本 `avgEncode` 的明確名稱，涵蓋前處理至輸出回呼。
- `contentProcessedMs`：TCP payload 提交至 Network.framework contentProcessed 回呼，不代表平板收到、解碼或顯示完成；UDP 不輸出此 TCP 指標。
- `completionQueueWaitMs`：送出回呼至 frameQueue 處理的等待。
- `frameCapacitySkip`、`keepaliveCapacitySkip`、`refinementCapacitySkip`：編碼容量限制跳過的次數，與網路 dropped 分開；`sendCapacityHit` 是網路提交容量限制次數。
- `inFlight`、`pending`、`pendingBytes`：觀測到的應用層在途幀／待送槽統計，不含作業系統 socket 緩衝；`sum` 是觀測值加總，判斷峰值用 `max`。

計時器每個編碼器最多保留 64 筆待回呼時間，不保留影像。回呼可早於提交 API 返回；兩種耗時分開聚合。兩路每秒報告不可合併成螢幕動畫 FPS。診斷本身仍有時間戳與同步成本，需以實機確認影響；加入記錄不代表已修復卡頓。


### 重複幀提交節奏（2026-10-28）

重複畫面補送上限改為既有暖機頻率（120 Hz → 30 fps、60 Hz → 15 fps），活動期不再用目標幀率填滿沒有新畫面的間隙。真實擷取幀仍走立即排入最新幀槽的路徑，不等待補送 timer；待處理新幀或在途編碼存在時先略過補送。暖機頻率、畫質、位元率與真實畫面目標幀率保持原值。新幀在途上限維持 120/90/60 Hz 對應 4/3/2，避免先前壓低上限的吞吐量回歸。

低延遲設定會記錄設定結果及讀回值：RealTime、AllowFrameReordering、MaximizePowerEfficiency、MaxFrameDelayCount。零幀延遲被拒絕時嘗試一幀，仍被拒絕則如實記錄。這不是切換 codec 或強制較低畫質的模式。硬體暖機恢復測試只驗證小尺寸測試畫面的提交／輸出路徑，不能替代雙平板 Mission Control 實測。

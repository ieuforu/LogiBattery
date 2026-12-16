**English** | [简体中文](README.zh-CN.md)

<div align="center">

# LogiBattery

**Ultra-lightweight, zero-Electron native macOS menu bar & WidgetKit battery monitor for Logitech wireless mice**

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-IOKit%20%2B%20SwiftUI%20%2B%20WidgetKit-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Size](https://img.shields.io/badge/App%20Size-~1.0%20MB-34C759)](#measured-performance--footprint)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Ditch bloated multi-hundred-MB Electron drivers. LogiBattery talks directly to Logitech Lightspeed, Bolt, and Unifying receivers over **HID++ 2.0** using pure native Swift + `IOKit`, showing live battery percentage, charging state, and low/full-charge alerts in your **macOS menu bar** and **Notification Center / Desktop widgets**.

</div>

---

## Preview

### Notification Center / Desktop Widget (2×1) & Menu Bar

<table>
  <tr>
    <td align="center" width="54%">
      <img src="assets/preview-widget-medium.png" alt="macOS Notification Center Medium Widget" width="100%" />
      <br />
      <sub>2×1 frosted-glass widget (click the card to refresh immediately)</sub>
    </td>
    <td align="center" width="46%">
      <img src="assets/preview-menubar.jpg" alt="macOS Menu Bar and Dropdown Menu" width="100%" />
      <br />
      <sub>Live menu bar ring icon + quick settings menu</sub>
    </td>
  </tr>
</table>

### Dynamic 1×1 Small Widget States

Matches Apple's native Batteries widget ring aesthetic and adapts automatically to device state:

<p align="center">
  <img src="assets/preview-widget-states.png" alt="1x1 Small Widget States" width="100%" />
</p>

---

## Key Features

- **Pure Native, Ultra-Lightweight**: Built with Swift (`IOKit` + `AppKit` + `SwiftUI` + `WidgetKit`) — zero Electron, zero WebView, zero third-party dependencies.
- **No Input Monitoring Permission Required**: Accesses only Logitech's vendor-specific HID++ channel (`UsagePage 0xFF00`) without reading keyboard or mouse input events.
- **Hardware Event-Stream + Single-Handle Cache (`v1.2.2`)**:
  - Reuses a **single `IOHIDManager`** on a background RunLoop, caching device name, type, and battery Feature slot after the first handshake so subsequent refreshes send **1 × 20-byte packet** (6 packets → 1 packet) with rotating `swId (1–15)` to prevent stale reply mismatches.
  - Enables and re-verifies receiver HID++ 1.0 Register `0x00` (`Wireless + Software Present`, `0x09`, read-modify-write) after macOS sleep/wake, listens for `0x1D4B` wireless status broadcasts, safely tears down IOHID callbacks on hotplug, and syncs cached state across wired USB-C and wireless modes.
  - Parses hardware `0x1004` / `0x1000` / `0x1001` broadcast battery reports directly with **zero extra USB queries**.
  - Stops timers completely while asleep (**0 USB polling while asleep**) and wakes instantly via hardware `0x41` / `0x1D4B` broadcasts or zero-permission `IORegistry` activity detection when a Lightspeed mouse resumes from RF idle sleep.
  - Adaptive fallback heartbeat: 60s while charging / 15 min on wireless / 0 polling when asleep or disconnected — **`0.0%` idle CPU**.
- **Isolated Alert Subprocess**: Native frosted-glass banner + alert sound run in a short-lived `--banner` subprocess that exits after fading out (5s), letting macOS reclaim 100% of CoreAudio and GPU memory so the menu bar app stays around **~13–16 MB** indefinitely.
- **Automatic Multi-Device Layout**: Identifies mice, keyboards, headsets, and gamepads via HID++ `0x0005`. When multiple Logitech peripherals are connected (e.g., Bolt / Unifying receivers), the 1×1 widget switches to a 2×2 grid and the 2×1 widget shows side-by-side rings.
- **Dynamic Icon States**:
  - Active wireless: green ring + solid mouse icon
  - Wired charging: green bolt icon + 12 o'clock ring cutout
  - Low battery: orange (`≤20%`) / red (`≤10%`)
  - Asleep: retains last known percentage with a hollow mouse icon ("Asleep") — no `--%` flicker
- **Low-Battery & Full-Charge Alerts**: Configurable low-battery threshold (`20%` / `15%` / `10%` / Off) plus an optional **100% full-charge reminder** to unplug and switch back to wireless, deduplicated per cycle across wired/wireless transitions with one-click test notification.
- **Click-to-Refresh Widgets**: Uses `AppIntents` + Darwin notifications to refresh battery state directly when you click the widget, without opening a main window.
- **Polished Defaults**: Menu-bar-only (`LSUIElement`, no Dock icon), toggleable "Icon + Percentage / Icon Only" display, and Launch at Login toggle.

---

## Measured Performance & Footprint

Measured on Apple Silicon Mac + **Logitech PRO X SUPERLIGHT 2 SE** (Lightspeed `0x046d:0xc547`):

| Metric | Measured Value |
| :--- | :--- |
| Total bundle size (App + Widget + Icon) | **~1.2 MB** (native single-arch) |
| Physical memory (`footprint`) | **~13–16 MB** (isolated banner subprocess, no growth) |
| Idle CPU usage | **0.0%** |
| Single HID++ battery read latency | ~60 ms cold handshake / **~20 ms cached single-packet** |
| Third-party dependencies / Electron | **0** |

---

## Supported Devices & Protocols

Implements Logitech **HID++ 2.0** directly over `IOKit`:

- **Wireless Receivers**:
  - **Lightspeed**: `0xC547`, `0xC539`, `0xC53F`, `0xC541`, `0xC545`, `0xC54D` (verified on **PRO X SUPERLIGHT 2 SE**)
  - **Logi Bolt**: `0xC548`
  - **Unifying / Nano**: `0xC52B`, `0xC52F`, `0xC532`, `0xC534`
- **USB Wired Charging**: Detects direct USB-C connection (e.g., `0xC09B`), deduplicates with the wireless receiver entry, and switches to charging state immediately.
- **Automatic HID++ 2.0 Battery Feature Fallback**:
  1. `0x1004` — Unified Battery (exact percentage & charging status on modern G / MX devices, with automatic 4-level fallback estimation when SoC reporting is unsupported)
  2. `0x1000` — Battery Status (classic HID++ 2.0 percentage & status)
  3. `0x1001` — Battery Voltage (Li-ion discharge curve estimation for older voltage-only devices)

---

## Quick Install (Local Build)

### Requirements
- macOS 14.0+ (verified on Apple Silicon)
- Xcode (with `xcodebuild`)

### One-Command Build & Install

```bash
git clone https://github.com/ieuforu/LogiBattery.git
cd LogiBattery
./scripts/build-and-install.sh
```

The script automatically:
1. Builds `LogiBattery.app` and embedded `LogiBatteryWidget.appex` in Release configuration
2. Installs to `/Applications/LogiBattery.app`
3. Registers the WidgetKit extension with LaunchServices and `pluginkit`
4. Launches the menu bar app

### Adding the Widget

1. Open macOS **Notification Center** (or right-click the desktop) → click **Edit Widgets**
2. Search for **`LogiBattery`**
3. Drag the **Small (1×1)** or **Medium (2×1)** widget into place

> **Tip**: Click the menu bar icon → **Low Battery Alert → Send Test Alert** to preview the frosted-glass banner (works with local ad-hoc signing without extra notification permissions and never steals keyboard focus).

---

## Project Structure

```text
LogiBattery/
├── Shared/
│   ├── BatteryModels.swift        # Shared models, JSON state store & Darwin refresh signaling
│   └── HIDPPBatteryReader.swift   # Pure Swift IOKit HID++ 2.0 reader & hardware event listener
├── App/
│   ├── LogiBatteryApp.swift       # AppKit menu bar app, alerts & Launch at Login
│   ├── BatteryBanner.swift        # Native frosted-glass banner fallback for ad-hoc builds
│   ├── AppIcon.icns               # Native app icon
│   ├── Info.plist                 # LSUIElement background agent config
│   └── LogiBattery.entitlements
├── Widget/
│   ├── LogiBatteryWidget.swift    # SwiftUI WidgetKit 1×1 / 2×1 widgets + AppIntent refresh
│   ├── Info.plist
│   └── LogiBatteryWidget.entitlements
├── scripts/
│   └── build-and-install.sh       # One-command build, install & widget registration script
└── assets/                        # README preview screenshots
```

---

## FAQ

**Q: Why not inject mouse battery directly into Apple's built-in Batteries widget?**  
Apple's built-in Batteries widget only reads system power, Apple devices (AirPods, Magic Keyboard, etc.), and standard Bluetooth GATT battery services, with no public API for third-party peripherals. Logitech's 2.4 GHz Lightspeed receivers speak private HID++ over USB, so a native WidgetKit extension is the cleanest approach without disabling SIP.

**Q: Does local ad-hoc signing require a paid Apple Developer account?**  
No. It builds out of the box with local ad-hoc signing (`Sign to Run Locally`) for both the menu bar app and WidgetKit extension. To distribute across machines, select your own signing certificate in `LogiBattery.xcodeproj`.

---

## License

[MIT](LICENSE)

# Airseam Architecture

Airseam combines **system-native AirPlay screen mirroring** (`uxplay.exe`) with an optional **ultra-low-latency direct RTP/UDP engine** (**Airseam Turbo**, v4.0+) and a **lightweight macOS input/clipboard companion** (`Airseam Link`) so Windows becomes a low-latency wireless display + KVM control surface for MacBooks and iPads.

## Dual-Engine Architecture

```text
  macOS / iPad                           Windows PC (Airseam.exe)
  ────────────                           ────────────────────────
  Native AirPlay Sender  ──(mDNS _airplay._tcp + RTP H.264/H.265)──▶  uxplay.exe (embedded GstD3D11/12)
                                                                             ▲
  Airseam Companion.app  ◀─(TCP 24810 JSON-line v2 + _airseam-link._tcp)────┤ AirseamLinkServer
  (NWBrowser + CGEvent)    mouse_delta / key / clipboard / 3s RTT ping      ├─ GlobalHotkeyHook / GlobalMouseHook
  + TurboStreamer.swift    turbo_request/start/stop/idr / screenTrusted     │
    (CGVirtualDisplay? + ──(UDP 24820 raw RTP H.265/H.264, 1200B MTU)──────▶ Airseam.exe --turbo-worker
     ScreenCaptureKit +                                                      (GStreamer 1.28.1 D3D11/D3D12/SW)
     VTCompressionSession)
```

- **AirPlay Channel (Default, Zero Mac Permissions)**: Delegates 100% to Apple AirPlay received by bundled `uxplay.exe`, embedded into Airseam's frameless Qt host via `SetParent` + `GetClientRect` sizing (`fullscreen` / `fit` / `native`). Requesting `1080p` high quality emits `1920x1088` so Apple devices prefer lower-latency H.265 over H.264.
- **Airseam Turbo Channel (v4.0 Option A, Direct RTP/UDP)**: Optional zero-overhead (`+0 MB`) direct path reusing the already-bundled **GStreamer 1.28.1** DLLs in an isolated `--turbo-worker` child process (`turbo_receiver.py`). macOS captures via `ScreenCaptureKit` (`queueDepth=3`, `showsCursor=true`, optional dynamic `CGVirtualDisplay` headless extended display), encodes via hardware `VTCompressionSession` (HEVC Main / H.264 High fallback, `AllowFrameReordering=false`, `DataRateLimits`, BT.709), and streams RFC 7798/6184 RTP/UDP to Windows `d3d11h265dec ! d3d11videosink` (`sync=false qos=false async=false`, auto-fallback to `avdec_h265`/`avdec_h264`). `GstRTPPacketLost` events trigger instant TCP-signaled `turbo_idr` (`ForceKeyFrame`) recovery.
- **Control & Clipboard Channel**: Custom low-latency JSON-line TCP bridge v2 (`link_protocol.py` / `airseam_link.py`, backwards-compatible with v1 clients) with 6-digit pairing authentication, mDNS auto-discovery (`_airseam-link._tcp`), heartbeat watchdog & sleep/wake recovery, coalesced relative mouse forwarding (`mouse_delta`), stateful modifier tracking (`_held_vks`), and password-manager-safe bidirectional clipboard sync.

## Module Map

| File | Responsibility |
| --- | --- |
| `main.py` | Qt GUI host (`ReceiverWindow`), `--turbo-worker` fast-path dispatcher, async startup orchestration (`_StartupWorker`), on-demand `WH_MOUSE_LL` gating, live health dashboard, AirPlay/Turbo mutual exclusion, sleep/wake recovery, overlay & tray |
| `turbo_receiver.py` | Isolated GStreamer 1.28.1 ctypes RTP/UDP receiver worker (`d3d11`/`d3d12` HW decode + `avdec_*` SW fallback, `GstVideoOverlay` HWND binding, `GstRTPPacketLost` IDR probe, `--self-test`) |
| `i18n.py` | Lightweight bilingual localization (`auto` / `zh` / `en`) across Qt UI, tray, overlay, and status messages |
| `win32_hooks.py` | Win32 ctypes bindings, `is_window_owned_by_us`, `embed_sdl_window`, `_SystemCursorHider`, `GlobalHotkeyHook`, `GlobalMouseHook`, concealed clipboard format check |
| `runtime_ops.py` | `--onedir` fast `uxplay` resolution, persistent `GST_REGISTRY`, surgical per-port Hyper-V/WSL avoidance (`choose_uxplay_ports`), live `run_health_check()` (`dns-sd` + `netstat` + multicast route check), 1-click Bonjour `1067` / `224.0.0.251/32` pin repair |
| `config.py` | `Settings` dataclass, `%APPDATA%\Airseam\config.json` persistence (auto-migrating legacy `Airflow`), bilingual option tables, validation & autostart registry management |
| `settings_dialog.py` | Bilingual tabbed dark Qt settings UI + background thread helper `_BgTask` for network diagnostics/tuning |
| `airseam_link.py` | Multi-threaded `TCP_NODELAY` server, 333Hz relative delta coalescing, pairing auth, Mac AirPlay visibility telemetry (`airplay_scan`), and Bonjour `_airseam-link._tcp` advertiser |
| `link_protocol.py` | JSON-line framing, Windows `vkCode` to macOS `CGKeyCode` presets (`mac_physical`, `win_habit`, `passthrough`), concealed clipboard marker matcher |
| `lanshare.py` | Bilingual read-only LAN HTTP server serving `.dmg` one-click download, 6-digit pairing token card, and terminal fallback |
| `netutil.py` / `netopt.py` / `netdiag.py` | Non-blocking cached LAN IP selector (filtering FlClash/Tailscale/WSL/Hyper-V), P50/P95/P99 latency probe, TCP Quick-ACK (`TcpAckFrequency=1`) & NIC tuning, diagnostics |
| `mac/AirseamCompanion.swift` | Zero-dependency Swift/AppKit/Network/Quartz menu-bar app: `NWBrowser` discovery + `_airplay._tcp` visibility scan, heartbeat watchdog, sleep/wake recovery, GUI pairing dialog, LaunchAgent toggle, `org.nspasteboard.ConcealedType` filter, zero-suppression `CGEvent` injection, Turbo menu integration |
| `mac/TurboStreamer.swift` | Native `ScreenCaptureKit` + `VTCompressionSession` + RFC 7798/6184 RTP/UDP sender with dynamic ObjC `CGVirtualDisplay` wrapper (zero private linker symbols) |
| `installer/Airseam.iss` | Inno Setup 6 Windows installer packaging PyInstaller `--onedir` output |

## CI/CD Release Pipeline

- `.github/workflows/ci.yml`: Runs `py_compile` + `pytest -v` (`QT_QPA_PLATFORM=offscreen`) on `windows-latest` and compiles the Universal (`arm64` + `x86_64`) `Airseam Companion.app` + `Airseam-Companion-universal.dmg` on `macos-latest`.
- `.github/workflows/release.yml`: Triggered on `v*` git tags — builds the Universal `.dmg` first, bundles it inside the Windows `--onedir` PyInstaller build (both Inno Setup `-setup.exe` and `-portable.zip`), and publishes all artifacts to GitHub Releases under GPL-3.0.

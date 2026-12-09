![](./Images/Mouse.jpg)

# Smooth Scroll Acceleration for Windows 11
### *Physics-based smooth scroll with momentum and acceleration — works across all applications and all monitors*

**Run with AutoHotkey v2 on Windows.** Open the [Smooth Scroll script](./Smooth-Scroll-Acceleration_Smooth_v_15.ahk) and select **Download raw file** on GitHub. Follow the [setup instructions](#run-the-script) to start it or switch from an existing EXE.

---

## About this fork

This project builds on [MihaiCiprianChezan's original Smooth Scroll Acceleration](https://github.com/MihaiCiprianChezan/Smooth-Scroll-Acceleration-for-Window11-in-all-apps), which is MIT-licensed.

This fork extends the original momentum-scrolling implementation with:

- A live settings GUI with adjustable presets.
- Japanese and English localization.
- Per-application profiles and an option to disable acceleration for individual apps.
- A repeatable Windows executable build and GitHub Actions workflow.

[View changes from the upstream project](https://github.com/Mainlst/Smooth-Scroll-Acceleration-for-Window11-in-all-apps/compare/MihaiCiprianChezan:main...Mainlst:main).

---

## What It Does

Windows scrolls in fixed, mechanical steps. This script replaces that with **physics-based momentum scrolling** — the kind you experience on Android or macOS trackpads, but for any mouse wheel, in any application.

Slow wheel movement produces gentle, precise scrolling. Fast or repeated scrolling builds momentum and glides to a natural stop. Reversing direction kills momentum immediately. Every parameter is tunable via a plain `.ini` file — no recompilation needed.

---

## Features

- **Adaptive acceleration** driven by two physics factors:
  - **Scroll velocity** — how fast you're turning the wheel
  - **Scroll combo** — momentum multiplier that builds with rapid repeated scrolling
- **Natural momentum decay** — scrolling glides to a smooth stop, friction adjustable
- **Direction reversal kills momentum instantly** — no overshoot
- **Works on all monitors in a multi-monitor setup** — hover-to-scroll on any inactive screen
- **Universal application compatibility** — Win32, Chrome, Edge, Firefox, Electron, VS Code, terminals, everything
- **Zero configuration required** — `SmoothScroll.ini` is auto-created with sane defaults on first run
- **Built-in settings window** — choose a preset or tune every value from the tray icon
- **Japanese UI support** — menus, settings, notifications, and validation messages automatically follow the Windows display language
- **Per-application profiles** — automatically use different scroll behavior for each executable
- **Per-application disable switch** — forward one wheel notch per click in selected applications, with acceleration and momentum turned off
- **Live tuning** — GUI changes apply immediately; direct `.ini` editing remains available
- **Lightweight** — pure AutoHotkey v2, no dependencies, no background services

---

## How It Works

### Two-Layer Architecture

In applications with acceleration enabled, each real mouse wheel notch triggers two layers of scroll delivery.

**Layer 1 — Routing**  
A lightweight low-level mouse hook (`WH_MOUSE_LL`) observes physical discrete wheel notches (`|delta|` is a multiple of `120`) and passes the genuine hardware event straight through via `CallNextHookEx` without re-sending the physical click. Windows routes the original hardware event to whichever window is under the cursor — on any monitor, active or inactive, including elevated windows. Injected wheel events (`LLMHF_INJECTED` or the script's own `dwExtraInfo` tag), sub-notch high-resolution/touchpad scrolling, and modifier chords (`Ctrl`/`Shift`/`Alt`/`Win` + wheel) pass through untouched so feedback loops and touchpad runaway cannot occur.

**Layer 2 — Smoothness**  
The remaining scroll budget (based on velocity and combo, with bounded debt and clamped 16-bit wheel deltas so momentum can never overflow or reverse direction) is drained by a high-frequency animation timer (~8 ms frames) using OS-level `SendInput` (`MOUSEEVENTF_WHEEL`) with fractional deltas, falling back to `PostMessageW` (`WM_MOUSEWHEEL`) on an enabled same-process target only if `SendInput` fails. Because Windows routes `SendInput` natively, smooth momentum works across Electron/Chromium apps (VS Code, Antigravity, ChatGPT, Chrome), WinUI 3/UWP apps, and Win32 apps without getting dropped by disabled GPU child windows (`Intermediate D3D Window`).

### Scroll Combo
A momentum multiplier that grows when you scroll repeatedly within a short time window (default: 250 ms). Each rapid notch adds `+0.3×` to the multiplier, up to a cap of `3×`. If you pause, the combo resets to `1×` on the next notch.

### Scroll Velocity
Measures time between wheel notches and translates faster spinning into stronger acceleration. Combined with the combo multiplier, this produces an effect that feels proportional to physical intent — gentle flicks scroll a little, fast spins scroll a lot.

### Multi-Monitor, DPI, and Conflict Safety
Several edge cases are handled automatically:

- **Stale frame cancellation** — a generation counter (`g_gen`) is incremented on every new scroll event. Any in-flight animation frame from a previous scroll checks the counter before posting and bails if it has changed.
- **Window, process, boundary, and input guards** — Per-Monitor DPI awareness keeps screen coordinates aligned across scaled displays. Momentum stops immediately if the cursor leaves the window bounds, another application comes under the cursor, a mouse button is clicked, a modifier or navigation key is pressed, or an Excel worksheet reaches the top scroll boundary.
- **Conflicting scroll utility warning** — If another scroll hook app (such as `SmoothScroll.exe`) is running simultaneously, injected events are ignored to prevent loops and a warning is shown in the tray notification and settings window.

---

## Configuration

On first run, `SmoothScroll.ini` is created next to the script/executable with these defaults:

```ini
[Settings]

; Total notch budget per slow single click.
; 1.0 = same as one real notch.  2.0 = double.
baseNotches = 1.5

; Hard cap on notch budget per click.
maxNotches = 10.0

; Combo multiplier growth per rapid click.
comboStep = 0.3

; Maximum combo multiplier.
maxCombo = 3.0

; Clicks faster than this (ms) build the combo.
comboWindow = 250

; Momentum friction per frame. 0.78=snappy  0.86=balanced  0.92=floaty
friction = 0.83

; Stop animating when debt drops below this (notches).
minDebt = 0.02

; Animation timer interval ms. Lower = smoother, higher = lighter CPU.
frameMs = 8

; How strongly wheel speed amplifies scrolling.
velInfluence = 0.35

; Higher values smooth speed changes more heavily.
velSmoothing = 0.45

; Maximum velocity contribution.
velCap = 2.5

; Pause in ms before velocity memory resets.
velTimeout = 600
```

Right-click the tray icon and choose **Settings...** to edit these values in the built-in GUI. The **Gentle**, **Balanced**, and **Floaty** presets provide useful starting points; **Save & Apply** writes the values to `SmoothScroll.ini` and applies them immediately without restarting.

### Display language

Open the tray menu and choose **Language** to select **Automatic (Windows setting)**, **Japanese**, or **English**. The choice is saved in `SmoothScroll.ini` and remains active after restarting the application. Automatic mode uses Japanese when the Windows language is Japanese and English otherwise.

### Per-application profiles

The settings window detects the executable names of currently running applications. To create an application-specific profile:

1. Start the application you want to configure.
2. Open **Settings...** from the Smooth Scroll tray icon.
3. Select the executable under **Create a profile for a running application** and click **Create application profile**.
4. Adjust its values or choose a preset, then click **Save & Apply**.

Enable **Disable for this app** and choose **Save & Apply** to turn off acceleration and momentum for that application. Smooth Scroll lets the native hardware wheel input pass through unmodified without adding momentum. Clear the checkbox and save again to restore acceleration. You can also pause or resume acceleration at any time from the tray menu (**Pause acceleration**). The script maintains its low-level mouse hook during idle intervals every 15 seconds.

Whenever the mouse wheel is used, Smooth Scroll identifies the executable under the cursor and applies its profile automatically. Applications without a profile use **Default (all applications)**. Momentum is reset when moving between applications so one application's scroll state does not leak into another.

Profiles are stored in the same `SmoothScroll.ini` file under `[Profiles]` and `[Profile:application.exe]` sections.

Direct `.ini` editing is still supported: edit any value, then right-click the tray icon → **Reload Config**. Delete the file to reset to built-in defaults.

---

## Usage

### Run the script

1. Install [AutoHotkey v2](https://www.autohotkey.com/) from the official website.
2. Save `Smooth-Scroll-Acceleration_Smooth_v_15.ahk` in the folder where you want to keep the app. If you already use Smooth Scroll, place the script beside your existing `SmoothScroll.ini` to keep your settings and per-application profiles. Exit any running copy from its tray menu.
3. Double-click the `.ahk` file. Right-click its tray icon and choose **Settings...** to check your settings.

To start the script at sign-in, press **Win + R**, enter `shell:startup`, and place a shortcut to the `.ahk` file there. If the folder already has a shortcut to `Smooth-Scroll-Acceleration.exe`, replace that shortcut with the new one.

### Download a workflow build

Open a completed [Build Windows executable](https://github.com/Mainlst/Smooth-Scroll-Acceleration-for-Window11-in-all-apps/actions/workflows/build-windows.yml) run and select an artifact from that revision.

- **Smooth-Scroll-Acceleration-Source** contains the script and its license. Extract the ZIP and follow the script setup above.
- **Smooth-Scroll-Acceleration-Windows-x64** contains the standalone `Smooth-Scroll-Acceleration.exe` for Windows 64-bit. It runs without installing AutoHotkey.

The standalone EXE is unsigned. Windows 11 Smart App Control can block it when Windows cannot verify its safety. Microsoft Defender SmartScreen can also warn about an unrecognized download. If Smart App Control blocks the EXE, use the script setup above. [Microsoft's Smart App Control FAQ](https://support.microsoft.com/en-us/windows/security/threat-malware-protection/smart-app-control-frequently-asked-questions)

### Build a standalone Windows executable

On a Windows 10 or 11 PC, double-click `build-windows.cmd`. It downloads verified copies of AutoHotkey v2 and the official Ahk2Exe compiler, then creates:

```text
dist\Smooth-Scroll-Acceleration.exe
```

The build requires PowerShell 5.1 or later and an internet connection for the first run. Locally built executables are also unsigned.

---

## Requirements

- Windows 10 / 11 (64-bit)
- AutoHotkey v2.0+ *(only if running the script directly)*

---

## License

MIT — free to use, modify, and distribute.

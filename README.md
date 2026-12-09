![](./Images/Mouse.jpg)

# Smooth Scroll Acceleration for Windows 11
### *Mouse-wheel acceleration and adjustable momentum for Windows*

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

Each wheel click sends one scroll step immediately. Faster clicks add more distance, which the script delivers over a short glide. Reversing direction clears the previous direction’s pending movement. You can tune the acceleration and glide in Settings or in `SmoothScroll.ini`.

---

## Features

- **Adaptive acceleration** driven by two physics factors:
  - **Scroll velocity** — how fast you're turning the wheel
  - **Scroll combo** — momentum multiplier that builds with rapid repeated scrolling
- **Natural momentum decay** — scrolling glides to a smooth stop, friction adjustable
- **Direction reversal** — clears the old glide and starts scrolling in the new direction
- **Multi-monitor support** — the script tracks the window under the pointer in screen coordinates
- **Zero configuration required** — `SmoothScroll.ini` is auto-created with sane defaults on first run
- **Built-in settings window** — choose a preset or tune every value from the tray icon
- **Japanese UI support** — menus, settings, notifications, and validation messages automatically follow the Windows display language
- **Per-application profiles** — automatically use different scroll behavior for each executable
- **Per-application disable switch** — forward one wheel notch per click in selected applications, with acceleration and momentum turned off
- **Live tuning** — GUI changes apply immediately; direct `.ini` editing remains available
- **Lightweight** — pure AutoHotkey v2, no dependencies, no background services

---

## How It Works

### Wheel input and acceleration

The default scrolling behavior follows the November 18, 2026 version. AutoHotkey’s `WheelUp` and `WheelDown` hotkeys intercept each wheel action. The handler reads the profile for the application under the pointer and uses `Send` to reissue one wheel notch in the same direction.

The interval between hotkey activations determines the speed boost. Repeated clicks also build a combo. With the default profile, clicks less than 250 ms apart raise the combo multiplier by 0.3, up to 3×. The script combines the base distance, combo and speed boost, applies the per-click limit, and adds any distance beyond the reissued notch to the glide.

### Momentum

An animation timer posts `WM_MOUSEWHEEL` messages directly to the top-level window under the pointer. Each frame can carry a fraction of a wheel notch. The script limits unusually large deltas to the range the message can represent, so a fast spin keeps its direction. The application determines how much movement it displays for these messages.

The default requested timer interval is 8 ms. At the default friction of 0.83, each frame uses 17% of the remaining distance. Repeated clicks add distance while the timer keeps running. The glide ends when the remaining distance falls below the stop threshold, the pointer leaves the saved window bounds, or a window from another process comes under the pointer. A reversal clears pending distance, resets the combo and velocity, and sends the first notch in the new direction immediately.

The tray and Settings window can warn about other running scroll utilities, such as `SmoothScroll.exe`.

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

; Requested interval between glide updates, in milliseconds.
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

Enable **Disable for this app** and choose **Save & Apply** to turn off acceleration for that application. Its wheel hotkeys still reissue one notch per activation and clear any glide. Clear the checkbox and save again to restore acceleration.

To pause scrolling assistance everywhere, choose **Pause acceleration** from the tray menu. This stops the glide and lets Windows handle the wheel directly. The script skips its periodic mouse-hook refresh while paused. Choose the same item again to resume using your profiles.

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

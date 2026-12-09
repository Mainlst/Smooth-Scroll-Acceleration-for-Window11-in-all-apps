#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent(true)

; =====================================================================
;  Smooth Scroll Acceleration v1.16.4 — Passthrough Hybrid Architecture
;
;  TWO-LAYER DESIGN:
;
;  Layer 1 — ROUTING (Native hardware passthrough via WH_MOUSE_LL):
;    A lightweight low-level mouse hook observes physical discrete wheel
;    notches (|delta| is a multiple of 120, non-injected, no modifiers)
;    and passes the genuine hardware input straight through via
;    CallNextHookEx without blocking or re-sending the physical click.
;    - Windows routes the genuine wheel event to the window under the
;      cursor on any monitor, active or inactive, including elevated
;      windows and apps where acceleration is disabled.
;    - Injected wheel events (LLMHF_INJECTED / LLMHF_LOWER_IL_INJECTED
;      or our own dwExtraInfo tag) from Layer 2 or other utilities
;      (such as SmoothScroll.exe) are ignored, eliminating mouse-hook
;      feedback loops by construction.
;    - Sub-notch high-resolution events (e.g. Precision Touchpad) and
;      modifier+wheel chords (Ctrl/Shift/Alt/Win) pass through untouched.
;
;  Layer 2 — SMOOTHNESS (Fractional SendInput MOUSEEVENTF_WHEEL in timer):
;    The hook posts an asynchronous message to this script, and the
;    remaining notch budget is drained by the animation timer using
;    OS-level SendInput(MOUSEEVENTF_WHEEL) with fractional deltas.
;    - Windows routes the fractional wheel input natively to the hovered
;      window on any monitor, active or inactive, with correct per-monitor
;      DPI coordinates — working across Electron/Chromium apps (VS Code,
;      Antigravity, ChatGPT, Chrome), WinUI 3/UWP, and Win32 apps without
;      falling into disabled GPU child windows ("Intermediate D3D Window").
;    - Falls back to PostMessageW(WM_MOUSEWHEEL) on an enabled same-process
;      target only if SendInput fails.
;
;  DUAL-SCREEN BUG FIX (generation counter):
;    When the user clicks screen B then scrolls, a stale AnimateScroll
;    frame from screen A's scroll might still be in-flight. The generation
;    counter (g_gen) is incremented on every new scroll event. AnimateScroll
;    snapshots it at frame start and bails before posting if it has changed.
;
;  CROSS-SCREEN LAYER 2 FIX:
;    Use the top-level HWND from MouseGetPos directly — correct for all
;    monitors. AnimateScroll checks cursor against the saved window
;    bounding rect and active process name to kill momentum cleanly when
;    the cursor leaves or focus switches to another application.
;
;  CONFIG: SmoothScroll.ini auto-created next to the script.
;  Right-click the tray icon > Settings... to edit and apply changes.
; =====================================================================

; ---- Per-monitor DPI awareness (set once at startup, never toggled in timers) ----
EnablePerMonitorDpiAwareness() {
    try {
        ; DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4, fallback PER_MONITOR_AWARE = -3
        if !DllCall("User32.dll\SetProcessDpiAwarenessContext", "Ptr", -4, "Int")
            DllCall("User32.dll\SetProcessDpiAwarenessContext", "Ptr", -3, "Int")
    }
}
EnablePerMonitorDpiAwareness()

; ---- Coordinate mode: screen coords for all mouse operations ----
CoordMode("Mouse", "Screen")
SetMouseDelay(-1)

; ---- Low-level mouse hook constants ----
global WH_MOUSE_LL := 14
global WM_MOUSEWHEEL := 0x020A
global WM_LBUTTONDOWN := 0x0201
global WM_RBUTTONDOWN := 0x0204
global WM_MBUTTONDOWN := 0x0207
global LLMHF_INJECTED_MASK := 0x03
global WHEEL_DELTA := 120
global INPUT_MOUSE := 0
global MOUSEEVENTF_WHEEL := 0x0800
global INJECTED_WHEEL_TAG := 0x53534132  ; "SSA2" — identifies Layer 2 SendInput frames
global INPUT_STRUCT_SIZE := (A_PtrSize = 8) ? 40 : 28
global INPUT_MOUSEDATA_OFFSET := A_PtrSize + 8
global INPUT_DWFLAGS_OFFSET := A_PtrSize + 12
global INPUT_EXTRAINFO_OFFSET := (A_PtrSize = 8) ? 32 : 24
global MSLLHOOKSTRUCT_EXTRAINFO_OFFSET := (A_PtrSize = 8) ? 24 : 20
global WM_APP_WHEEL := 0x8001
global WM_APP_STOP_MOMENTUM := 0x8002
global SBM_GETSCROLLINFO := 0x00EA
global SMTO_ABORTIFHUNG := 0x0002
global SIF_RANGE := 0x0001
global SIF_PAGE := 0x0002
global SIF_POS := 0x0004
global SBS_VERT := 0x0001
global GWL_STYLE := -16
global GA_ROOT := 2
global EXCEL_SCROLL_QUERY_TIMEOUT_MS := 2
global EXCEL_FAR_TOP_PX := 300
global EXCEL_FAR_POLL_MS := 50.0
global EXCEL_NEAR_TOP_PX := 120
global MAX_DEBT_NOTCHES := 120.0
global MAX_FRAME_WHEEL_DELTA := 2400
global MAX_SAFE_WHEEL_DELTA := 30000
global g_mouseHook := 0
global g_mouseHookProc := 0
global g_paused := false
global g_pauseMenuLabel := ""
global g_conflictBanner := 0

; ---- User interface language ----
; A_Language uses the Windows locale identifier. Japanese is 0411.
global g_languageMode := "auto"

L(english, japanese) {
    global g_languageMode
    useJapanese := g_languageMode = "ja" || (g_languageMode = "auto" && A_Language = "0411")
    return useJapanese ? japanese : english
}

; ---- Animation state ----
global g_debt     := 0.0   ; notch debt remaining (fractional notches)
global g_subDelta := 0.0   ; sub-pixel remainder carried across animation frames
global g_dir      := 1     ; +1 = up,  -1 = down
global g_timer    := false
global g_timerPeriod := 0
global g_srcWin   := 0     ; top-level HWND where scroll started
global g_srcX     := 0     ; cursor X at scroll start (screen coords)
global g_srcY     := 0     ; cursor Y at scroll start (screen coords)
global g_srcL     := 0     ; window rect left   (screen coords)
global g_srcT     := 0     ; window rect top    (screen coords)
global g_srcR     := 0     ; window rect right  (screen coords)
global g_srcB     := 0     ; window rect bottom (screen coords)
global g_gen      := 0     ; generation counter — incremented on every new scroll event
                            ; AnimateScroll captures it at start; if it changes mid-run
                            ; the frame is stale and bails before posting anything
global g_hookGen  := 0     ; incremented synchronously in LowLevelMouseProc on clicks/reversals
global g_lastFrameMs := -1.0
global g_excelLastPos := -1
global g_excelLastMin := 0
global g_excelLastQueryMs := -1000.0
global g_excelCachedWin := 0
global g_excelCachedSheet := 0
global g_excelCachedBar := 0
global g_excelCachedBarT := 0
global g_excelCachedBarB := 0

; ---- Combo / velocity state ----
global g_qpcFreq := 0
global g_qpcOrigin := 0
DllCall("Kernel32.dll\QueryPerformanceFrequency", "Int64*", &g_qpcFreq)
DllCall("Kernel32.dll\QueryPerformanceCounter", "Int64*", &g_qpcOrigin)
global g_lastTick := -1.0
global g_lastWheelTick := 0
global g_combo    := 1.0
global g_velocity := 0.0
global g_cachedProcHwnd := 0
global g_cachedProcName := ""

; ---- Config ----
global g_ini := A_ScriptDir "\SmoothScroll.ini"
global g_settingsGui := 0
global g_settingControls := Map()
global g_profileSelector := 0
global g_runningAppSelector := 0
global g_disableProfileCheckbox := 0
global g_profileNames := []
global g_profiles := Map()
global g_disabledApps := Map()
global g_defaultRuntimeSettings := Map()
global g_activeApp := ""
global g_previousApp := ""
global g_activeFriction := 0.83
global g_activeMinDebt := 0.02

LoadLanguageMode() {
    global g_ini, g_languageMode
    try mode := StrLower(Trim(IniRead(g_ini, "UI", "language", "auto")))
    catch
        mode := "auto"
    g_languageMode := (mode = "ja" || mode = "en") ? mode : "auto"
}

SetLanguageMode(mode, *) {
    global g_ini
    if (mode != "auto" && mode != "ja" && mode != "en")
        return
    try IniWrite(mode, g_ini, "UI", "language")
    catch as err {
        MsgBox(err.Message, L("Could not save language setting", "言語設定を保存できませんでした"), "Iconx")
        return
    }
    Reload()
}

DefaultSettings() {
    return Map(
        "baseNotches", 1.5,
        "maxNotches", 10.0,
        "comboStep", 0.3,
        "maxCombo", 3.0,
        "comboWindow", 250,
        "friction", 0.83,
        "minDebt", 0.02,
        "frameMs", 8,
        "velInfluence", 0.35,
        "velSmoothing", 0.45,
        "velCap", 2.5,
        "velTimeout", 600
    )
}

CfgF(key, default) {
    try {
        val := Trim(IniRead(g_ini, "Settings", key))
        return Float(val)
    } catch {
        return default
    }
}
CfgI(key, default) {
    try {
        val := Trim(IniRead(g_ini, "Settings", key))
        return Integer(val)
    } catch {
        return default
    }
}

ReloadConfig() {
    global g_baseNotches, g_maxNotches, g_comboStep, g_maxCombo
    global g_comboWindow, g_friction, g_minDebt, g_frameMs
    global g_velInfluence, g_velSmoothing, g_velCap, g_velTimeout
    defaults := DefaultSettings()
    g_baseNotches  := CfgF("baseNotches",  defaults["baseNotches"])
    g_maxNotches   := CfgF("maxNotches",   defaults["maxNotches"])
    g_comboStep    := CfgF("comboStep",    defaults["comboStep"])
    g_maxCombo     := CfgF("maxCombo",     defaults["maxCombo"])
    g_comboWindow  := CfgI("comboWindow",  defaults["comboWindow"])
    g_friction     := CfgF("friction",     defaults["friction"])
    g_minDebt      := CfgF("minDebt",      defaults["minDebt"])
    g_frameMs      := CfgI("frameMs",      defaults["frameMs"])
    g_velInfluence := CfgF("velInfluence", defaults["velInfluence"])
    g_velSmoothing := CfgF("velSmoothing", defaults["velSmoothing"])
    g_velCap       := CfgF("velCap",       defaults["velCap"])
    g_velTimeout   := CfgI("velTimeout",   defaults["velTimeout"])
    RefreshSettingsCache()
    TrayTip("Smooth Scroll", L("Config reloaded from SmoothScroll.ini", "SmoothScroll.ini から設定を再読み込みしました"), 1)
}

if !FileExist(g_ini) {
    iniText := "; ================================================================`n"
        . ";  SmoothScroll.ini  —  Smooth Scroll Acceleration v15`n"
        . "; ================================================================`n"
        . ";  Edit values below, save file, then right-click the tray icon`n"
        . ";  and choose Reload Config to apply changes instantly.`n"
        . ";  Delete this file entirely to reset everything to defaults.`n"
        . ";`n"
        . "; ----------------------------------------------------------------`n"
        . ";  QUICK PRESETS — paste the values you want into [Settings] below`n"
        . "; ----------------------------------------------------------------`n"
        . ";`n"
        . ";  GENTLE  — for high-DPI / hair-trigger mice (e.g. Alienware, Razer)`n"
        . ";    One wheel click scrolls a small, controlled amount.`n"
        . ";    Fast spinning builds very little extra momentum.`n"
        . ";    baseNotches=1.0  maxNotches=6.0   comboStep=0.2  maxCombo=2.0`n"
        . ";    comboWindow=200  friction=0.80    minDebt=0.02   frameMs=8`n"
        . ";    velInfluence=0.2 velSmoothing=0.6 velCap=1.5     velTimeout=400`n"
        . ";`n"
        . ";  BALANCED — smooth and natural for most mice  (DEFAULT)`n"
        . ";    baseNotches=1.5  maxNotches=10.0  comboStep=0.3  maxCombo=3.0`n"
        . ";    comboWindow=250  friction=0.83    minDebt=0.02   frameMs=8`n"
        . ";    velInfluence=0.35 velSmoothing=0.45 velCap=2.5   velTimeout=600`n"
        . ";`n"
        . ";  FLOATY  — for slow scroll wheels or trackballs`n"
        . ";    One click scrolls a lot. Fast spinning builds strong momentum`n"
        . ";    that glides for a long time before stopping.`n"
        . ";    baseNotches=3.0  maxNotches=20.0  comboStep=0.8  maxCombo=6.0`n"
        . ";    comboWindow=350  friction=0.92    minDebt=0.005  frameMs=8`n"
        . ";    velInfluence=0.5 velSmoothing=0.3 velCap=4.0     velTimeout=800`n"
        . ";`n"
        . "; ================================================================`n"
        . "[Settings]`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW MUCH DOES ONE WHEEL CLICK SCROLL?`n"
        . ";`n"
        . "; Each physical click of your scroll wheel is one step.`n"
        . "; This controls how many scroll steps are sent per click`n"
        . "; when scrolling slowly and casually (no speed, no momentum).`n"
        . ";`n"
        . ";   1.0 = one click scrolls exactly as Windows normally would`n"
        . ";   1.5 = one click scrolls 1.5x the normal amount`n"
        . ";   2.0 = one click scrolls twice the normal amount`n"
        . ";`n"
        . "; Lower this if even slow scrolling feels too fast.`n"
        . "; ----------------------------------------------------------------`n"
        . "baseNotches=1.5`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; MAXIMUM SCROLL AMOUNT PER CLICK (hard ceiling)`n"
        . ";`n"
        . "; No matter how fast you spin the wheel or how much momentum`n"
        . "; has built up, a single wheel click will never scroll more`n"
        . "; than this many steps. This prevents runaway scrolling.`n"
        . ";`n"
        . ";   6.0  = gentle cap, good for sensitive mice`n"
        . ";   10.0 = moderate cap`n"
        . ";   20.0 = very high, almost no ceiling`n"
        . ";`n"
        . "; Lower this if fast scrolling still feels out of control.`n"
        . "; ----------------------------------------------------------------`n"
        . "maxNotches=10.0`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW FAST DOES MOMENTUM BUILD WHEN SPINNING QUICKLY?`n"
        . ";`n"
        . "; When you spin the wheel rapidly, each successive click adds`n"
        . "; a momentum boost on top of the previous one — like pushing`n"
        . "; a swing repeatedly. This controls how big each boost is.`n"
        . ";`n"
        . ";   0.1 = very gradual buildup (many clicks to reach full speed)`n"
        . ";   0.3 = moderate buildup`n"
        . ";   0.8 = aggressive buildup (momentum surges after just a few clicks)`n"
        . ";`n"
        . "; Lower this if a few fast clicks already feel too powerful.`n"
        . "; ----------------------------------------------------------------`n"
        . "comboStep=0.3`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; MAXIMUM MOMENTUM MULTIPLIER (combo ceiling)`n"
        . ";`n"
        . "; The momentum boost from spinning quickly (see comboStep above)`n"
        . "; is capped at this multiplier. It stacks on top of baseNotches.`n"
        . ";`n"
        . "; Example: baseNotches=1.5 and maxCombo=3.0 means the fastest`n"
        . "; spinning scrolls at most 1.5 x 3.0 = 4.5 steps per click`n"
        . "; (before the hard ceiling maxNotches also kicks in).`n"
        . ";`n"
        . ";   2.0 = subtle maximum boost`n"
        . ";   4.0 = strong maximum boost`n"
        . ";   8.0 = extreme — scrolling becomes very aggressive at speed`n"
        . "; ----------------------------------------------------------------`n"
        . "maxCombo=3.0`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW LONG CAN A PAUSE BE AND STILL KEEP THE MOMENTUM GOING? (ms)`n"
        . ";`n"
        . "; If you click the wheel again within this many milliseconds of`n"
        . "; the previous click, the momentum keeps building (combo continues).`n"
        . "; If you wait longer than this, momentum resets on the next click.`n"
        . ";`n"
        . ";   150 = only very fast continuous spinning builds combo`n"
        . ";   250 = moderate — normal scrolling pace can build some combo`n"
        . ";   400 = wide window — even leisurely scrolling builds momentum`n"
        . ";`n"
        . "; Lower this if momentum builds even when scrolling slowly.`n"
        . "; ----------------------------------------------------------------`n"
        . "comboWindow=250`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW QUICKLY DOES THE GLIDE SLOW DOWN AND STOP?`n"
        . ";`n"
        . "; After you stop spinning the wheel, the scroll glides to a stop.`n"
        . "; This controls how quickly that happens — like friction on ice.`n"
        . ";`n"
        . ";   0.75 = high friction — stops very quickly, snappy feel`n"
        . ";   0.83 = medium friction — smooth, controlled stop`n"
        . ";   0.91 = low friction — long glide, floaty feel`n"
        . ";`n"
        . "; Lower this if scrolling keeps going too long after you stop.`n"
        . "; ----------------------------------------------------------------`n"
        . "friction=0.83`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; MINIMUM GLIDE THRESHOLD`n"
        . ";`n"
        . "; The glide animation stops completely once the remaining momentum`n"
        . "; drops below this value. Raise it to cut off the glide earlier`n"
        . "; (fewer tiny micro-scroll steps at the tail end of the animation).`n"
        . ";`n"
        . ";   0.01 = very long tail, animates almost to zero`n"
        . ";   0.02 = clean cutoff, recommended`n"
        . ";   0.05 = short tail, stops noticeably sooner`n"
        . "; ----------------------------------------------------------------`n"
        . "minDebt=0.02`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; ANIMATION SMOOTHNESS (timer interval in milliseconds)`n"
        . ";`n"
        . "; How often the glide animation updates. Lower = smoother but`n"
        . "; uses slightly more CPU. 8ms (~120fps) is imperceptible to the`n"
        . "; human eye. No reason to change this unless you have performance`n"
        . "; concerns on a very old machine.`n"
        . ";`n"
        . ";   8  = very smooth (~120 updates/sec)`n"
        . ";   16 = smooth (~60 updates/sec), lighter on CPU`n"
        . "; ----------------------------------------------------------------`n"
        . "frameMs=8`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW MUCH DOES SPINNING SPEED AMPLIFY THE SCROLL?`n"
        . ";`n"
        . "; The faster you spin the wheel, the more each click scrolls —`n"
        . "; on top of the combo boost. This controls how strongly that`n"
        . "; speed amplification kicks in.`n"
        . ";`n"
        . "; Formula: budget = baseNotches x combo x (1 + speed x velInfluence)`n"
        . ";`n"
        . ";   0.1  = speed has very little extra effect`n"
        . ";   0.35 = moderate speed amplification (default)`n"
        . ";   0.6  = fast spinning significantly boosts each click`n"
        . ";`n"
        . "; Lower this if fast spinning feels disproportionately powerful`n"
        . "; compared to slow scrolling.`n"
        . "; ----------------------------------------------------------------`n"
        . "velInfluence=0.35`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW STICKY IS THE SPEED MEMORY? (velocity smoothing)`n"
        . ";`n"
        . "; The script tracks how fast you are spinning and smooths it`n"
        . "; over time so sudden jerky movements don't spike the scroll`n"
        . "; amount. This controls the balance between old and new readings.`n"
        . ";`n"
        . "; Formula: smoothedSpeed = (old x velSmoothing) + (new x (1-velSmoothing))`n"
        . ";`n"
        . ";   0.2  = reacts quickly to speed changes, less smoothing`n"
        . ";   0.45 = balanced smoothing (default)`n"
        . ";   0.7  = very smooth, slow to respond to speed changes`n"
        . ";`n"
        . "; Raise this if scrolling speed feels erratic or spiky.`n"
        . "; Lower this if acceleration feels sluggish to respond.`n"
        . "; ----------------------------------------------------------------`n"
        . "velSmoothing=0.45`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; MAXIMUM SPEED CONTRIBUTION (velocity cap)`n"
        . ";`n"
        . "; The speed reading fed into the budget formula is capped at this`n"
        . "; value, no matter how fast you spin. This prevents extreme`n"
        . "; high-DPI mice or fast flicks from producing absurd scroll amounts.`n"
        . ";`n"
        . ";   1.0 = tight cap — fast spinning not much stronger than moderate`n"
        . ";   2.5 = moderate cap (default)`n"
        . ";   5.0 = loose cap — very fast spinning can produce strong bursts`n"
        . ";`n"
        . "; Lower this if ultra-fast flicks feel completely out of control.`n"
        . "; ----------------------------------------------------------------`n"
        . "velCap=2.5`n"
        . "`n"
        . "; ----------------------------------------------------------------`n"
        . "; HOW LONG A PAUSE RESETS THE SPEED READING? (ms)`n"
        . ";`n"
        . "; If you pause scrolling longer than this many milliseconds,`n"
        . "; the speed memory resets to zero — so your next scroll starts`n"
        . "; fresh with no carry-over velocity from before the pause.`n"
        . ";`n"
        . ";   300 = short pause resets speed (more responsive)`n"
        . ";   600 = moderate pause (default)`n"
        . ";   900 = long pause — speed carries over even after a long gap`n"
        . ";`n"
        . "; Lower this if residual speed from a previous scroll unexpectedly`n"
        . "; makes the next scroll too fast.`n"
        . "; ----------------------------------------------------------------`n"
        . "velTimeout=600`n"
        . "`n"
        . "[UI]`n"
        . "; auto = follow Windows language, ja = Japanese, en = English`n"
        . "language=auto`n"
    FileAppend(iniText, g_ini)
}

LoadLanguageMode()

global g_defaults     := DefaultSettings()
global g_baseNotches  := CfgF("baseNotches",  g_defaults["baseNotches"])
global g_maxNotches   := CfgF("maxNotches",   g_defaults["maxNotches"])
global g_comboStep    := CfgF("comboStep",    g_defaults["comboStep"])
global g_maxCombo     := CfgF("maxCombo",     g_defaults["maxCombo"])
global g_comboWindow  := CfgI("comboWindow",  g_defaults["comboWindow"])
global g_friction     := CfgF("friction",     g_defaults["friction"])
global g_minDebt      := CfgF("minDebt",      g_defaults["minDebt"])
global g_frameMs      := CfgI("frameMs",      g_defaults["frameMs"])
global g_velInfluence := CfgF("velInfluence", g_defaults["velInfluence"])
global g_velSmoothing := CfgF("velSmoothing", g_defaults["velSmoothing"])
global g_velCap       := CfgF("velCap",       g_defaults["velCap"])
global g_velTimeout   := CfgI("velTimeout",   g_defaults["velTimeout"])

CurrentDefaultSettings() {
    global g_baseNotches, g_maxNotches, g_comboStep, g_maxCombo
    global g_comboWindow, g_friction, g_minDebt, g_frameMs
    global g_velInfluence, g_velSmoothing, g_velCap, g_velTimeout
    return Map(
        "baseNotches", g_baseNotches,
        "maxNotches", g_maxNotches,
        "comboStep", g_comboStep,
        "maxCombo", g_maxCombo,
        "comboWindow", g_comboWindow,
        "friction", g_friction,
        "minDebt", g_minDebt,
        "frameMs", g_frameMs,
        "velInfluence", g_velInfluence,
        "velSmoothing", g_velSmoothing,
        "velCap", g_velCap,
        "velTimeout", g_velTimeout
    )
}

NormalizeAppName(name) {
    return StrLower(Trim(name))
}

LoadProfiles() {
    global g_ini, g_profiles, g_disabledApps, g_defaultRuntimeSettings
    profiles := Map()
    disabledApps := Map()
    try profileIndex := IniRead(g_ini, "Profiles")
    catch
        profileIndex := ""

    loop parse profileIndex, "`n", "`r" {
        separator := InStr(A_LoopField, "=")
        if !separator
            continue
        appName := NormalizeAppName(SubStr(A_LoopField, 1, separator - 1))
        enabled := Trim(SubStr(A_LoopField, separator + 1))
        if (appName = "" || (enabled != "0" && enabled != "1"))
            continue

        section := "Profile:" appName
        values := Map()
        for definition in SettingDefinitions() {
            key := definition[1]
            fallback := g_defaultRuntimeSettings[key]
            values[key] := definition[6] ? CfgProfileI(section, key, fallback) : CfgProfileF(section, key, fallback)
        }
        profiles[appName] := values
        if (enabled = "0")
            disabledApps[appName] := true
    }
    g_profiles := profiles
    g_disabledApps := disabledApps
}

CfgProfileF(section, key, default) {
    global g_ini
    try return Float(Trim(IniRead(g_ini, section, key)))
    catch
        return default
}

CfgProfileI(section, key, default) {
    global g_ini
    try return Integer(Trim(IniRead(g_ini, section, key)))
    catch
        return default
}

RefreshSettingsCache() {
    global g_defaultRuntimeSettings, g_previousApp
    StopScrollMomentum()
    g_defaultRuntimeSettings := CurrentDefaultSettings()
    LoadProfiles()
    g_previousApp := ""
}

GetPreciseMs() {
    global g_qpcFreq, g_qpcOrigin
    if (g_qpcFreq > 0) {
        qpc := 0
        DllCall("Kernel32.dll\QueryPerformanceCounter", "Int64*", &qpc)
        return ((qpc - g_qpcOrigin) * 1000.0) / g_qpcFreq
    }
    return Float(A_TickCount)
}

GetWindowProcessNameCached(hwnd) {
    global g_cachedProcHwnd, g_cachedProcName
    if !hwnd
        return ""
    if (hwnd = g_cachedProcHwnd)
        return g_cachedProcName
    try appName := NormalizeAppName(WinGetProcessName("ahk_id " hwnd))
    catch
        appName := ""
    g_cachedProcHwnd := hwnd
    g_cachedProcName := appName
    return appName
}

GetScrollSettings(hwnd) {
    global g_profiles, g_defaultRuntimeSettings, g_activeApp
    appName := GetWindowProcessNameCached(hwnd)
    g_activeApp := appName
    return g_profiles.Has(appName) ? g_profiles[appName] : g_defaultRuntimeSettings
}

ResetExcelScrollTracking() {
    global g_excelLastPos, g_excelLastMin, g_excelLastQueryMs
    global g_excelCachedWin, g_excelCachedSheet, g_excelCachedBar, g_excelCachedBarT, g_excelCachedBarB
    g_excelLastPos := -1
    g_excelLastMin := 0
    g_excelLastQueryMs := -1000.0
    g_excelCachedWin := 0
    g_excelCachedSheet := 0
    g_excelCachedBar := 0
    g_excelCachedBarT := 0
    g_excelCachedBarB := 0
}

StopAnimationTimer() {
    global g_debt, g_subDelta, g_timer, g_timerPeriod, g_lastFrameMs, g_cachedProcHwnd, g_cachedProcName
    g_debt := 0.0
    g_subDelta := 0.0
    g_timer := false
    g_timerPeriod := 0
    g_lastFrameMs := -1.0
    g_cachedProcHwnd := 0
    g_cachedProcName := ""
    ResetExcelScrollTracking()
    SetTimer(AnimateScroll, 0)
}

StopScrollMomentum() {
    global g_combo, g_velocity, g_gen, g_lastTick
    g_gen++
    StopAnimationTimer()
    g_combo := 1.0
    g_velocity := 0.0
    g_lastTick := -1.0
}

ClampWheelDelta(delta) {
    global MAX_SAFE_WHEEL_DELTA
    val := Integer(Round(delta))
    if (val > MAX_SAFE_WHEEL_DELTA)
        return MAX_SAFE_WHEEL_DELTA
    if (val < -MAX_SAFE_WHEEL_DELTA)
        return -MAX_SAFE_WHEEL_DELTA
    return val
}

MaxDebtForNotches(maxNotches) {
    global MAX_DEBT_NOTCHES
    return Min(Max(maxNotches * 4.0, 20.0), MAX_DEBT_NOTCHES)
}

ComputeClampedVelocity(prevVelocity, deltaMs, velSmoothing, velCap, velTimeout) {
    if (deltaMs >= 0.0 && deltaMs < velTimeout) {
        ; Clamp instantaneous speed before smoothing so 1-2 ms bursts cannot
        ; saturate velocity memory for seconds afterward.
        spd := Min(300.0 / Max(deltaMs, 8.0), velCap)
        return Min(prevVelocity * velSmoothing + spd * (1.0 - velSmoothing), velCap)
    }
    return 0.0
}

GetCursorWindowInfo(&cx, &cy, &hWin, &hCtrl) {
    global GA_ROOT
    static ptBuf := Buffer(8, 0)
    cx := 0
    cy := 0
    hWin := 0
    hCtrl := 0
    if !DllCall("User32.dll\GetCursorPos", "Ptr", ptBuf.Ptr, "Int")
        return false
    cx := NumGet(ptBuf, 0, "Int")
    cy := NumGet(ptBuf, 4, "Int")
    if (A_PtrSize = 8)
        hCtrl := DllCall("User32.dll\WindowFromPoint", "Int64", (cx & 0xFFFFFFFF) | ((cy & 0xFFFFFFFF) << 32), "Ptr")
    else
        hCtrl := DllCall("User32.dll\WindowFromPoint", "Int", cx, "Int", cy, "Ptr")
    if !hCtrl
        return false
    hWin := DllCall("User32.dll\GetAncestor", "Ptr", hCtrl, "UInt", GA_ROOT, "Ptr")
    if !hWin
        hWin := hCtrl
    return true
}

GetWindowBounds(hwnd, &left, &top, &right, &bottom) {
    static rectBuf := Buffer(16, 0)
    if (!hwnd || !DllCall("User32.dll\GetWindowRect", "Ptr", hwnd, "Ptr", rectBuf.Ptr, "Int"))
        return false
    left := NumGet(rectBuf, 0, "Int")
    top := NumGet(rectBuf, 4, "Int")
    right := NumGet(rectBuf, 8, "Int")
    bottom := NumGet(rectBuf, 12, "Int")
    return true
}

GetMouseButtonKeyState() {
    flags := 0
    if (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x01, "Short") < 0)  ; VK_LBUTTON -> MK_LBUTTON
        flags |= 0x0001
    if (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x02, "Short") < 0)  ; VK_RBUTTON -> MK_RBUTTON
        flags |= 0x0002
    if (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x04, "Short") < 0)  ; VK_MBUTTON -> MK_MBUTTON
        flags |= 0x0010
    if (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x05, "Short") < 0)  ; VK_XBUTTON1 -> MK_XBUTTON1
        flags |= 0x0020
    if (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x06, "Short") < 0)  ; VK_XBUTTON2 -> MK_XBUTTON2
        flags |= 0x0040
    return flags
}

HasModifierKeyDown() {
    return (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x10, "Short") < 0)  ; VK_SHIFT
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x11, "Short") < 0)  ; VK_CONTROL
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x12, "Short") < 0)  ; VK_MENU (Alt)
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x5B, "Short") < 0)  ; VK_LWIN
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x5C, "Short") < 0)  ; VK_RWIN
}

HasNavigationKeyDown() {
    return (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x26, "Short") < 0)  ; VK_UP
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x28, "Short") < 0)  ; VK_DOWN
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x25, "Short") < 0)  ; VK_LEFT
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x27, "Short") < 0)  ; VK_RIGHT
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x21, "Short") < 0)  ; VK_PRIOR (PageUp)
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x22, "Short") < 0)  ; VK_NEXT (PageDown)
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x24, "Short") < 0)  ; VK_HOME
        || (DllCall("User32.dll\GetAsyncKeyState", "Int", 0x23, "Short") < 0)  ; VK_END
}

GetWindowClassName(hwnd) {
    static classBuf := Buffer(128, 0)
    if !hwnd
        return ""
    len := DllCall("User32.dll\GetClassNameW", "Ptr", hwnd, "Ptr", classBuf.Ptr, "Int", 64, "Int")
    return len > 0 ? StrGet(classBuf, len, "UTF-16") : ""
}

PointInWindowRect(hwnd, x, y) {
    static rectBuf := Buffer(16, 0)
    if (!hwnd || !DllCall("User32.dll\GetWindowRect", "Ptr", hwnd, "Ptr", rectBuf.Ptr, "Int"))
        return false
    return x >= NumGet(rectBuf, 0, "Int") && x < NumGet(rectBuf, 8, "Int")
        && y >= NumGet(rectBuf, 4, "Int") && y < NumGet(rectBuf, 12, "Int")
}

FindExcelSheetHwnd(curWin, curCtrl, cx, cy) {
    if curCtrl {
        probe := curCtrl
        loop 4 {
            cls := GetWindowClassName(probe)
            if (cls = "EXCEL7")
                return probe
            if (cls = "NUIPane" || cls = "MsoWorkPane" || cls = "MsoCommandBar")
                return 0
            probe := DllCall("User32.dll\GetParent", "Ptr", probe, "Ptr")
            if (!probe || probe = curWin)
                break
        }
        ctrlCls := GetWindowClassName(curCtrl)
        if (curCtrl != curWin && ctrlCls != "XLDESK")
            return 0
    }

    hDesk := DllCall("User32.dll\FindWindowExW", "Ptr", curWin, "Ptr", 0, "Str", "XLDESK", "Ptr", 0, "Ptr")
    if !hDesk
        return 0

    hSheet := 0
    while (hSheet := DllCall("User32.dll\FindWindowExW", "Ptr", hDesk, "Ptr", hSheet, "Str", "EXCEL7", "Ptr", 0, "Ptr")) {
        if (DllCall("User32.dll\IsWindowVisible", "Ptr", hSheet, "Int") && PointInWindowRect(hSheet, cx, cy))
            return hSheet
    }
    return 0
}

FindExcelVerticalScrollbar(excel7Hwnd, cy, &outTop := 0, &outBottom := 0) {
    global GWL_STYLE, SBS_VERT
    static rectBuf := Buffer(16, 0)
    outTop := 0
    outBottom := 0
    if !excel7Hwnd
        return 0

    bestBar := 0
    bestTop := 0
    bestBottom := 0
    bestDist := 0x7FFFFFFF
    hBar := 0
    while (hBar := DllCall("User32.dll\FindWindowExW", "Ptr", excel7Hwnd, "Ptr", hBar, "Str", "NUIScrollbar", "Ptr", 0, "Ptr")) {
        if !DllCall("User32.dll\IsWindowVisible", "Ptr", hBar, "Int")
            continue
        style := DllCall("User32.dll\GetWindowLongW", "Ptr", hBar, "Int", GWL_STYLE, "Int")
        if ((style & SBS_VERT) = 0)
            continue
        if !DllCall("User32.dll\GetWindowRect", "Ptr", hBar, "Ptr", rectBuf.Ptr, "Int")
            continue
        barL := NumGet(rectBuf, 0, "Int")
        barT := NumGet(rectBuf, 4, "Int")
        barR := NumGet(rectBuf, 8, "Int")
        barB := NumGet(rectBuf, 12, "Int")
        if (barB - barT <= barR - barL)
            continue
        if (cy >= barT && cy < barB) {
            outTop := barT
            outBottom := barB
            return hBar
        }
        dist := cy < barT ? (barT - cy) : (cy - barB)
        if (dist < bestDist) {
            bestDist := dist
            bestBar := hBar
            bestTop := barT
            bestBottom := barB
        }
    }
    outTop := bestTop
    outBottom := bestBottom
    return bestBar
}

ResolveExcelVerticalScrollbarCached(curWin, curCtrl, cx, cy) {
    global g_excelCachedWin, g_excelCachedSheet, g_excelCachedBar, g_excelCachedBarT, g_excelCachedBarB
    if (curWin && curWin = g_excelCachedWin && g_excelCachedBar
        && cy >= g_excelCachedBarT && cy < g_excelCachedBarB
        && (curCtrl = g_excelCachedSheet || curCtrl = g_excelCachedBar
            || (curCtrl && DllCall("User32.dll\GetParent", "Ptr", curCtrl, "Ptr") = g_excelCachedBar))
        && DllCall("User32.dll\IsWindow", "Ptr", g_excelCachedBar, "Int")) {
        return g_excelCachedBar
    }

    excel7Hwnd := FindExcelSheetHwnd(curWin, curCtrl, cx, cy)
    if !excel7Hwnd
        return 0
    hBar := FindExcelVerticalScrollbar(excel7Hwnd, cy, &barT, &barB)
    if !hBar
        return 0

    g_excelCachedWin := curWin
    g_excelCachedSheet := excel7Hwnd
    g_excelCachedBar := hBar
    g_excelCachedBarT := barT
    g_excelCachedBarB := barB
    return hBar
}

; Non-blocking cross-process scrollbar query using SendMessageTimeoutW(SBM_GETSCROLLINFO)
; instead of GetScrollInfo(SB_CTL), which blocks indefinitely on Excel's UI thread when
; Excel is busy repainting during fast scrolling. Call outside Critical("On") whenever possible.
QueryExcelScrollbarInfo(hBar, &nPos, &nMin, &nMax, &nPage) {
    global SBM_GETSCROLLINFO, SIF_RANGE, SIF_PAGE, SIF_POS, SMTO_ABORTIFHUNG, EXCEL_SCROLL_QUERY_TIMEOUT_MS
    if !hBar
        return false
    siBuf := Buffer(28, 0)
    NumPut("UInt", 28, siBuf, 0)
    NumPut("UInt", SIF_RANGE | SIF_PAGE | SIF_POS, siBuf, 4)
    result := 0
    ok := DllCall("User32.dll\SendMessageTimeoutW", "Ptr", hBar, "UInt", SBM_GETSCROLLINFO, "UPtr", 0, "Ptr", siBuf.Ptr, "UInt", SMTO_ABORTIFHUNG, "UInt", EXCEL_SCROLL_QUERY_TIMEOUT_MS, "UPtr*", &result, "UPtr")
    if (!ok || !result)
        return false

    nMin := NumGet(siBuf, 8, "Int")
    nMax := NumGet(siBuf, 12, "Int")
    nPage := NumGet(siBuf, 16, "UInt")
    nPos := NumGet(siBuf, 20, "Int")
    return true
}

LowLevelMouseProc(nCode, wParam, lParam) {
    global g_timer, g_dir, g_hookGen, g_paused, WM_MOUSEWHEEL, WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN
    global LLMHF_INJECTED_MASK, WHEEL_DELTA, WM_APP_WHEEL, WM_APP_STOP_MOMENTUM
    global INJECTED_WHEEL_TAG, MSLLHOOKSTRUCT_EXTRAINFO_OFFSET

    ; Sign-check 32-bit nCode safely on 64-bit AutoHotkey (bit 31 clear => nCode >= 0).
    if ((nCode & 0xFFFFFFFF) < 0x80000000 && !A_IsSuspended && !g_paused) {
        msg := wParam & 0xFFFFFFFF
        if (msg = WM_MOUSEWHEEL) {
            flags := NumGet(lParam, 12, "UInt")
            extraInfo := NumGet(lParam, MSLLHOOKSTRUCT_EXTRAINFO_OFFSET, "UPtr")
            rawDelta := NumGet(lParam, 10, "Short")
            if (rawDelta != 0) {
                if ((flags & LLMHF_INJECTED_MASK) || extraInfo = INJECTED_WHEEL_TAG) {
                    ; Ignore injected wheel events (our own Layer 2 SendInput frames,
                    ; other scroll utilities, or OS/driver synthesis) so feedback loops
                    ; and self-cancellation can never occur.
                } else if (Mod(Abs(rawDelta), WHEEL_DELTA) != 0 || HasModifierKeyDown()) {
                    ; High-resolution wheel / touchpad sub-notch delta or modifier chord:
                    ; pass through natively and stop any active wheel momentum.
                    if g_timer {
                        g_hookGen++
                        DllCall("User32.dll\PostMessageW", "Ptr", A_ScriptHwnd, "UInt", WM_APP_STOP_MOMENTUM, "UPtr", 0, "Ptr", 0)
                    }
                } else {
                    ; Genuine discrete physical wheel notch(es).
                    ; Pass the hardware event through as Layer 1 and trigger Layer 2 asynchronously.
                    if (g_timer && ((rawDelta > 0 ? 1 : -1) != g_dir))
                        g_hookGen++
                    evtTime := NumGet(lParam, 16, "UInt")
                    DllCall("User32.dll\PostMessageW", "Ptr", A_ScriptHwnd, "UInt", WM_APP_WHEEL, "UPtr", rawDelta + 32768, "Ptr", evtTime)
                }
            }
        } else if (g_timer && (msg = WM_LBUTTONDOWN || msg = WM_RBUTTONDOWN || msg = WM_MBUTTONDOWN)) {
            g_hookGen++
            DllCall("User32.dll\PostMessageW", "Ptr", A_ScriptHwnd, "UInt", WM_APP_STOP_MOMENTUM, "UPtr", 0, "Ptr", 0)
        }
    }
    return DllCall("User32.dll\CallNextHookEx", "Ptr", 0, "Int", nCode, "UPtr", wParam, "Ptr", lParam, "Ptr")
}

InstallWheelHook() {
    global g_mouseHook, g_mouseHookProc, WH_MOUSE_LL
    if g_mouseHook
        return true
    if !g_mouseHookProc
        g_mouseHookProc := CallbackCreate(LowLevelMouseProc, "Fast", 3)
    hMod := DllCall("Kernel32.dll\GetModuleHandleW", "Ptr", 0, "Ptr")
    g_mouseHook := DllCall("User32.dll\SetWindowsHookExW", "Int", WH_MOUSE_LL, "Ptr", g_mouseHookProc, "Ptr", hMod, "UInt", 0, "Ptr")
    return g_mouseHook != 0
}

UninstallWheelHook(*) {
    global g_mouseHook, g_mouseHookProc
    if g_mouseHook {
        DllCall("User32.dll\UnhookWindowsHookEx", "Ptr", g_mouseHook)
        g_mouseHook := 0
    }
    if g_mouseHookProc {
        CallbackFree(g_mouseHookProc)
        g_mouseHookProc := 0
    }
}

MaintainWheelHook() {
    global g_mouseHook, g_timer, g_lastWheelTick
    ; Reinstall only during a quiet gap so an active scroll is never interrupted.
    if A_IsSuspended || g_timer || (g_lastWheelTick && A_TickCount - g_lastWheelTick < 1000)
        return
    if g_mouseHook {
        DllCall("User32.dll\UnhookWindowsHookEx", "Ptr", g_mouseHook)
        g_mouseHook := 0
    }
    InstallWheelHook()
}

OnWheelMessage(wParam, lParam, msg, hwnd) {
    Critical("On")
    rawDelta := Integer(wParam) - 32768
    evtTime := lParam & 0xFFFFFFFF
    ScrollAccel(rawDelta, evtTime)
    return 0
}

OnStopMomentumMessage(wParam, lParam, msg, hwnd) {
    Critical("On")
    StopScrollMomentum()
    return 0
}

DetectConflictingScrollApps() {
    selfPid := DllCall("Kernel32.dll\GetCurrentProcessId", "UInt")
    candidates := ["SmoothScroll.exe", "WizMouse.exe", "KatMouse.exe", "AlwaysMouseWheel.exe", "ScrollNavigator.exe"]
    found := []
    for exeName in candidates {
        pid := ProcessExist(exeName)
        if (pid && pid != selfPid)
            found.Push(exeName)
    }
    return found
}

FormatConflictWarning(conflicts) {
    if !conflicts.Length
        return ""
    names := ""
    for index, exeName in conflicts
        names .= (index > 1 ? ", " : "") exeName
    return L("Warning: Another scroll utility is running (" names "). Close it to avoid double scrolling.",
        "注意: 別のスクロールアプリ（" names "）が実行中です。二重スクロールを防ぐため終了してください。")
}

NotifyConflictingScrollApps() {
    warning := FormatConflictWarning(DetectConflictingScrollApps())
    if (warning != "")
        TrayTip("Smooth Scroll", warning, 2)
}

RefreshConflictBanner() {
    global g_conflictBanner
    if !IsObject(g_conflictBanner)
        return
    g_conflictBanner.Value := FormatConflictWarning(DetectConflictingScrollApps())
}

TogglePause(*) {
    global g_paused, g_pauseMenuLabel
    g_paused := !g_paused
    if g_paused {
        StopScrollMomentum()
        A_TrayMenu.Check(g_pauseMenuLabel)
    } else {
        A_TrayMenu.Uncheck(g_pauseMenuLabel)
    }
}

RefreshSettingsCache()

; =====================================================================
;  Settings GUI
; =====================================================================
SettingDefinitions() {
    return [
        ["baseNotches",  L("Slow scroll amount", "低速時のスクロール量"),       L("Normal wheel notches per click", "ホイール1目盛りあたりの基本量"),       0.1, 20.0, false],
        ["maxNotches",   L("Maximum scroll amount", "最大スクロール量"),        L("Hard limit per wheel click", "ホイール1目盛りあたりの上限"),           1.0, 100.0, false],
        ["comboStep",    L("Momentum build-up", "加速の増加量"),               L("Boost added by each rapid click", "連続操作ごとに加わる加速量"),          0.0, 5.0, false],
        ["maxCombo",     L("Maximum momentum", "最大加速倍率"),                L("Maximum combo multiplier", "連続操作による加速倍率の上限"),           1.0, 20.0, false],
        ["comboWindow",  L("Combo interval (ms)", "連続判定時間 (ms)"),        L("Time in which clicks build momentum", "この時間内の操作で加速を継続"),     50, 2000, true],
        ["friction",     L("Glide / friction", "滑らかさ／摩擦"),              L("Higher values glide for longer", "大きいほど長く滑らかに動く"),          0.5, 0.99, false],
        ["minDebt",      L("Stop threshold", "停止しきい値"),                 L("Higher values stop the tail earlier", "大きいほど余韻を早く停止"),         0.001, 1.0, false],
        ["frameMs",      L("Frame interval (ms)", "フレーム間隔 (ms)"),        L("8 = ~120 Hz, 16 = ~60 Hz", "8 = 約120 Hz、16 = 約60 Hz"),            1, 100, true],
        ["velInfluence", L("Speed influence", "速度の影響度"),                 L("How strongly wheel speed accelerates", "ホイール速度による加速の強さ"),      0.0, 5.0, false],
        ["velSmoothing", L("Speed smoothing", "速度の平滑化"),                 L("Higher values react more gradually", "大きいほど緩やかに速度が変化"),       0.0, 0.99, false],
        ["velCap",       L("Maximum speed boost", "速度加速の上限"),            L("Limit for speed-based acceleration", "速度による加速量の上限"),            0.0, 20.0, false],
        ["velTimeout",   L("Speed reset delay (ms)", "速度リセット時間 (ms)"), L("Pause before speed memory is cleared", "速度の記憶を消去するまでの停止時間"), 50, 5000, true]
    ]
}

ReadCurrentSettings() {
    defaults := DefaultSettings()
    values := Map()
    for definition in SettingDefinitions() {
        key := definition[1]
        values[key] := definition[6] ? CfgI(key, defaults[key]) : CfgF(key, defaults[key])
    }
    return values
}

GetSelectedProfile() {
    global g_profileSelector, g_profileNames
    if !IsObject(g_profileSelector)
        return ""
    index := g_profileSelector.Value
    return (index >= 1 && index <= g_profileNames.Length) ? g_profileNames[index] : ""
}

RefreshProfileSelector(selectedApp := "") {
    global g_profileSelector, g_profileNames, g_profiles, g_disabledApps
    if !IsObject(g_profileSelector)
        return

    selectedApp := NormalizeAppName(selectedApp)
    labels := [L("Default (all applications)", "既定（すべてのアプリ）")]
    g_profileNames := [""]
    selectedIndex := 1
    for appName, settings in g_profiles {
        label := appName
        if g_disabledApps.Has(appName)
            label .= L(" (disabled)", "（無効）")
        labels.Push(label)
        g_profileNames.Push(appName)
        if (appName = selectedApp)
            selectedIndex := labels.Length
    }

    g_profileSelector.Delete()
    g_profileSelector.Add(labels)
    g_profileSelector.Choose(selectedIndex)
}

RefreshRunningApps(*) {
    global g_runningAppSelector
    if !IsObject(g_runningAppSelector)
        return

    seen := Map()
    appNames := []
    for hwnd in WinGetList() {
        try appName := NormalizeAppName(WinGetProcessName("ahk_id " hwnd))
        catch
            continue
        if (appName = "" || seen.Has(appName))
            continue
        seen[appName] := true
        appNames.Push(appName)
    }

    g_runningAppSelector.Delete()
    if appNames.Length {
        g_runningAppSelector.Add(appNames)
        g_runningAppSelector.Choose(1)
    } else {
        g_runningAppSelector.Add([L("No running applications found", "実行中のアプリが見つかりません")])
        g_runningAppSelector.Choose(1)
    }
}

ProfileSelectionChanged(*) {
    global g_profiles, g_disabledApps, g_disableProfileCheckbox, g_settingControls
    appName := GetSelectedProfile()
    if (appName != "" && g_profiles.Has(appName))
        FillSettingsForm(g_profiles[appName])
    else
        FillSettingsForm(ReadCurrentSettings())

    isAppProfile := appName != ""
    disabled := isAppProfile && g_disabledApps.Has(appName)
    if IsObject(g_disableProfileCheckbox) {
        g_disableProfileCheckbox.Enabled := isAppProfile
        g_disableProfileCheckbox.Value := disabled
    }
    for key, control in g_settingControls
        control.Enabled := !disabled
}

ProfileDisabledChanged(*) {
    global g_disableProfileCheckbox, g_settingControls
    disabled := IsObject(g_disableProfileCheckbox) && g_disableProfileCheckbox.Value
    for key, control in g_settingControls
        control.Enabled := !disabled
}

AddApplicationProfile(*) {
    global g_ini, g_runningAppSelector, g_profiles
    if !IsObject(g_runningAppSelector) || !g_runningAppSelector.Value
        return
    appName := NormalizeAppName(g_runningAppSelector.Text)
    if (appName = "" || appName = NormalizeAppName(L("No running applications found", "実行中のアプリが見つかりません")))
        return

    if !g_profiles.Has(appName) {
        try {
            IniWrite(1, g_ini, "Profiles", appName)
            for key, value in CurrentDefaultSettings()
                IniWrite(value, g_ini, "Profile:" appName, key)
            ReloadConfig()
        } catch as err {
            MsgBox(err.Message, L("Could not create profile", "プロファイルを作成できませんでした"), "Iconx")
            return
        }
    }

    RefreshProfileSelector(appName)
    ProfileSelectionChanged()
}

DeleteApplicationProfile(*) {
    global g_ini
    appName := GetSelectedProfile()
    if (appName = "") {
        MsgBox(L("The default profile cannot be deleted.", "既定のプロファイルは削除できません。"), "Smooth Scroll", "Iconi")
        return
    }

    answer := MsgBox(L("Delete the profile for " appName "?", appName " のプロファイルを削除しますか？"),
        L("Delete application profile", "アプリ別プロファイルの削除"), "YesNo Icon?")
    if (answer != "Yes")
        return

    try {
        IniDelete(g_ini, "Profiles", appName)
        IniDelete(g_ini, "Profile:" appName)
        ReloadConfig()
    } catch as err {
        MsgBox(err.Message, L("Could not delete profile", "プロファイルを削除できませんでした"), "Iconx")
        return
    }
    RefreshProfileSelector()
    ProfileSelectionChanged()
}

PresetSettings(name) {
    switch name {
        case "Gentle":
            return Map("baseNotches", 1.0, "maxNotches", 6.0, "comboStep", 0.2, "maxCombo", 2.0,
                "comboWindow", 200, "friction", 0.80, "minDebt", 0.02, "frameMs", 8,
                "velInfluence", 0.2, "velSmoothing", 0.6, "velCap", 1.5, "velTimeout", 400)
        case "Floaty":
            return Map("baseNotches", 3.0, "maxNotches", 20.0, "comboStep", 0.8, "maxCombo", 6.0,
                "comboWindow", 350, "friction", 0.92, "minDebt", 0.005, "frameMs", 8,
                "velInfluence", 0.5, "velSmoothing", 0.3, "velCap", 4.0, "velTimeout", 800)
        default:
            return DefaultSettings()
    }
}

FillSettingsForm(values) {
    global g_settingControls
    for key, value in values
        g_settingControls[key].Value := value
}

ApplySettingsPreset(name, *) {
    FillSettingsForm(PresetSettings(name))
}

ParseSetting(definition) {
    global g_settingControls
    key := definition[1]
    label := definition[2]
    minimum := definition[4]
    maximum := definition[5]
    isInteger := definition[6]
    raw := Trim(g_settingControls[key].Value)

    pattern := isInteger ? "^\d+$" : "^(?:\d+(?:\.\d*)?|\.\d+)$"
    if !RegExMatch(raw, pattern)
        throw Error(L(label " must be a valid " (isInteger ? "whole number." : "number."),
            label "には有効な" (isInteger ? "整数" : "数値") "を入力してください。"))

    value := isInteger ? Integer(raw) : Float(raw)
    if (value < minimum || value > maximum)
        throw Error(L(label " must be between " minimum " and " maximum ".",
            label "は " minimum "～" maximum " の範囲で入力してください。"))
    return value
}

SaveSettings(*) {
    global g_ini, g_disableProfileCheckbox
    try {
        values := Map()
        for definition in SettingDefinitions()
            values[definition[1]] := ParseSetting(definition)

        if (values["maxNotches"] < values["baseNotches"])
            throw Error(L("Maximum scroll amount must be at least the slow scroll amount.",
                "最大スクロール量は低速時のスクロール量以上にしてください。"))

        appName := GetSelectedProfile()
        section := appName = "" ? "Settings" : "Profile:" appName
        if (appName != "")
            IniWrite(g_disableProfileCheckbox.Value ? 0 : 1, g_ini, "Profiles", appName)
        for key, value in values
            IniWrite(value, g_ini, section, key)

        ReloadConfig()
        RefreshProfileSelector(appName)
        ProfileSelectionChanged()
        target := appName = "" ? L("the default profile", "既定のプロファイル") : appName
        MsgBox(L("Settings for " target " were saved and applied immediately.",
            target " の設定を保存し、すぐに適用しました。"), "Smooth Scroll", "Iconi")
    } catch as err {
        MsgBox(err.Message, L("Invalid setting", "設定値が正しくありません"), "Iconx")
    }
}

ResetSettings(*) {
    appName := GetSelectedProfile()
    if (appName = "") {
        prompt := L("Restore all fields to the built-in Balanced defaults?", "すべての項目を内蔵の「標準」設定に戻しますか？")
        values := DefaultSettings()
    } else {
        prompt := L("Copy the current default profile into the fields for " appName "?",
            "現在の既定プロファイルの値を " appName " にコピーしますか？")
        values := CurrentDefaultSettings()
    }
    answer := MsgBox(prompt "`n`n" L("Changes are not saved until you click Save && Apply.",
        "［保存して適用］を押すまで変更は保存されません。"),
        L("Restore settings", "設定を復元"), "YesNo Icon?")
    if (answer = "Yes")
        FillSettingsForm(values)
}

HideSettings(*) {
    global g_settingsGui
    g_settingsGui.Hide()
}

ShowSettings(*) {
    global g_settingsGui, g_settingControls, g_profileSelector, g_runningAppSelector, g_disableProfileCheckbox, g_conflictBanner

    if IsObject(g_settingsGui) {
        selectedApp := GetSelectedProfile()
        RefreshProfileSelector(selectedApp)
        RefreshRunningApps()
        ProfileSelectionChanged()
        RefreshConflictBanner()
        g_settingsGui.Show()
        return
    }

    g_settingsGui := Gui("+MinSize700x748", L("Smooth Scroll Settings", "Smooth Scroll 設定"))
    g_settingsGui.SetFont("s9", "Segoe UI")
    g_settingsGui.OnEvent("Close", HideSettings)
    g_settingsGui.OnEvent("Escape", HideSettings)

    g_settingsGui.SetFont("s15 w600")
    g_settingsGui.AddText("xm ym", L("Smooth Scroll Settings", "Smooth Scroll 設定"))
    g_settingsGui.SetFont("s9 w400")
    g_settingsGui.AddText("xm y+4 c666666", L("Create per-application profiles or tune the default used by every other application.",
        "アプリ別プロファイルを作成するか、すべてのアプリで使う既定値を調整します。"))

    g_settingsGui.AddGroupBox("xm y+14 w680 h128", L("Application profile", "アプリ別プロファイル"))
    g_settingsGui.AddText("x30 yp+23 w300", L("Profile being edited", "編集中のプロファイル"))
    g_profileSelector := g_settingsGui.AddDropDownList("x30 y+3 w300", [L("Default (all applications)", "既定（すべてのアプリ）")])
    deleteProfileButton := g_settingsGui.AddButton("x345 yp-1 w145", L("Delete profile", "プロファイルを削除"))
    g_disableProfileCheckbox := g_settingsGui.AddCheckBox("x505 yp+4 w155", L("Disable for this app", "このアプリでは無効"))

    g_settingsGui.AddText("x30 y+15 w300", L("Create a profile for a running application", "実行中のアプリ用プロファイルを作成"))
    g_runningAppSelector := g_settingsGui.AddDropDownList("x30 y+3 w300", [L("Scanning...", "検索中...")])
    refreshAppsButton := g_settingsGui.AddButton("x345 yp-1 w100", L("Refresh", "更新"))
    addProfileButton := g_settingsGui.AddButton("x455 yp w190", L("Create application profile", "プロファイルを作成"))

    g_profileSelector.OnEvent("Change", ProfileSelectionChanged)
    deleteProfileButton.OnEvent("Click", DeleteApplicationProfile)
    g_disableProfileCheckbox.OnEvent("Click", ProfileDisabledChanged)
    refreshAppsButton.OnEvent("Click", RefreshRunningApps)
    addProfileButton.OnEvent("Click", AddApplicationProfile)

    g_settingsGui.AddGroupBox("xm y+14 w680 h62", L("Presets for the selected profile", "選択したプロファイルのプリセット"))
    gentleButton := g_settingsGui.AddButton("xp+14 yp+24 w105", L("Gentle", "控えめ"))
    balancedButton := g_settingsGui.AddButton("x+10 w105", L("Balanced", "標準"))
    floatyButton := g_settingsGui.AddButton("x+10 w105", L("Floaty", "ゆったり"))
    gentleButton.OnEvent("Click", ApplySettingsPreset.Bind("Gentle"))
    balancedButton.OnEvent("Click", ApplySettingsPreset.Bind("Balanced"))
    floatyButton.OnEvent("Click", ApplySettingsPreset.Bind("Floaty"))

    g_settingControls := Map()
    definitions := SettingDefinitions()
    loop 2 {
        column := A_Index
        startX := column = 1 ? 20 : 360
        rowStart := column = 1 ? 1 : 7
        rowEnd := column = 1 ? 6 : 12
        y := 292
        loop rowEnd - rowStart + 1 {
            definition := definitions[rowStart + A_Index - 1]
            key := definition[1]
            g_settingsGui.SetFont("s9 w600")
            g_settingsGui.AddText("x" startX " y" y " w195", definition[2])
            g_settingsGui.SetFont("s9 w400")
            g_settingControls[key] := g_settingsGui.AddEdit("x" (startX + 205) " y" (y - 3) " w75", "")
            g_settingsGui.AddText("x" startX " y+2 w280 c666666", definition[3])
            y += 62
        }
    }

    saveButton := g_settingsGui.AddButton("xm y670 w130 h34 Default", L("Save && Apply", "保存して適用"))
    resetButton := g_settingsGui.AddButton("x+10 w160 h34", L("Use default values", "既定値を使用"))
    cancelButton := g_settingsGui.AddButton("x+230 w130 h34", L("Close", "閉じる"))
    saveButton.OnEvent("Click", SaveSettings)
    resetButton.OnEvent("Click", ResetSettings)
    cancelButton.OnEvent("Click", HideSettings)

    g_settingsGui.SetFont("s9 w600")
    g_conflictBanner := g_settingsGui.AddText("xm y712 w680 cB03000", "")
    g_settingsGui.SetFont("s9 w400")

    RefreshProfileSelector()
    RefreshRunningApps()
    ProfileSelectionChanged()
    RefreshConflictBanner()
    g_settingsGui.Show("w700 h748")
}

; =====================================================================
;  SendWheelInput — inject fractional wheel delta via OS SendInput
;  Uses the genuine Windows high-resolution mouse wheel pipeline so
;  Electron/Chromium (VS Code, Antigravity, ChatGPT, Chrome), WinUI 3,
;  UWP, and Win32 apps all receive properly routed, DPI-scaled events
;  without hitting disabled GPU child windows ("Intermediate D3D Window").
;  delta: positive=up, negative=down
; =====================================================================
SendWheelInput(delta) {
    global INPUT_MOUSE, MOUSEEVENTF_WHEEL, INJECTED_WHEEL_TAG
    global INPUT_STRUCT_SIZE, INPUT_MOUSEDATA_OFFSET, INPUT_DWFLAGS_OFFSET, INPUT_EXTRAINFO_OFFSET
    static inputBuf := 0

    safeDelta := ClampWheelDelta(delta)
    if (safeDelta = 0)
        return true

    if !IsObject(inputBuf) {
        inputBuf := Buffer(INPUT_STRUCT_SIZE, 0)
        NumPut("UInt", INPUT_MOUSE, inputBuf, 0)
        NumPut("UInt", MOUSEEVENTF_WHEEL, inputBuf, INPUT_DWFLAGS_OFFSET)
        NumPut("UPtr", INJECTED_WHEEL_TAG, inputBuf, INPUT_EXTRAINFO_OFFSET)
    }
    NumPut("Int", safeDelta, inputBuf, INPUT_MOUSEDATA_OFFSET)
    return DllCall("User32.dll\SendInput", "UInt", 1, "Ptr", inputBuf.Ptr, "Int", INPUT_STRUCT_SIZE, "UInt") = 1
}

; =====================================================================
;  ResolvePostMessageTarget — pick a safe HWND for PostMessageW fallback
;  Skips disabled or cross-process child controls (such as Chromium's
;  sandboxed GPU "Intermediate D3D Window") that accept PostMessageW
;  without forwarding WM_MOUSEWHEEL to their parent window.
; =====================================================================
ResolvePostMessageTarget(curWin, curCtrl) {
    if (!curCtrl || curCtrl = curWin)
        return curWin
    if !DllCall("User32.dll\IsWindowEnabled", "Ptr", curCtrl, "Int")
        return curWin
    winPid := 0
    ctrlPid := 0
    DllCall("User32.dll\GetWindowThreadProcessId", "Ptr", curWin, "UInt*", &winPid)
    DllCall("User32.dll\GetWindowThreadProcessId", "Ptr", curCtrl, "UInt*", &ctrlPid)
    if (!ctrlPid || ctrlPid != winPid)
        return curWin
    return curCtrl
}

; =====================================================================
;  PostWheelMsg — fallback WM_MOUSEWHEEL injection into a window queue
;  Used only if OS SendInput fails.
;  delta: positive=up, negative=down
;  x, y:  screen coordinates (lParam) — always screen coords for WM_MOUSEWHEEL
;  Note:  & 0xFFFF masks to 16 bits, preserving two's-complement sign for
;         negative screen coordinates on monitors left/above primary.
; =====================================================================
PostWheelMsg(hwnd, delta, x, y) {
    global WM_MOUSEWHEEL
    if !hwnd
        return false
    safeDelta := ClampWheelDelta(delta)
    if (safeDelta = 0)
        return true
    wParam := ((safeDelta & 0xFFFF) << 16) | GetMouseButtonKeyState()
    lParam := ((Integer(y) & 0xFFFF) << 16) | (Integer(x) & 0xFFFF)
    return DllCall("User32.dll\PostMessageW", "Ptr", hwnd, "UInt", WM_MOUSEWHEEL, "UPtr", wParam, "Ptr", lParam, "Int") != 0
}

; =====================================================================
;  ScrollAccel — fires asynchronously after each physical wheel notch
;  Layer 1 already passed the genuine hardware event straight to Windows;
;  this function only schedules the extra Layer 2 smoothness budget.
; =====================================================================
ScrollAccel(rawDelta, evtTime := 0) {
    global g_debt, g_subDelta, g_dir, g_timer, g_timerPeriod, g_srcWin, g_srcX, g_srcY, g_srcL, g_srcT, g_srcR, g_srcB, g_gen
    global g_lastTick, g_combo, g_velocity
    global g_activeApp, g_previousApp, g_activeFriction, g_activeMinDebt
    global g_disabledApps
    global g_lastWheelTick, WHEEL_DELTA
    global g_excelLastPos, g_excelLastMin, g_excelLastQueryMs

    if (rawDelta = 0)
        return
    dir := rawDelta > 0 ? 1 : -1
    notches := Min(Max(Abs(rawDelta) // WHEEL_DELTA, 1), 4)

    ; Wheel events and animation frames share the same momentum and target.
    previousCritical := A_IsCritical
    Critical("On")
    try {
        g_lastWheelTick := A_TickCount
        if !GetCursorWindowInfo(&mx, &my, &hWin, &hCtrl) {
            StopScrollMomentum()
            return
        }
        settings := GetScrollSettings(hWin)
        if g_disabledApps.Has(g_activeApp) {
            StopScrollMomentum()
            return
        }
        ; In Excel, check the top boundary only when starting a fresh upward scroll (or already at top).
        ; During active upward scrolling, AnimateScroll polls non-blockingly outside Critical("On")
        ; so rapid wheel notches never make cross-process calls on the WH_MOUSE_LL thread.
        now := GetPreciseMs()
        if (g_activeApp = "excel.exe" && dir > 0) {
            shouldCheckTop := (!g_timer || g_dir <= 0 || (g_excelLastPos >= 0 && g_excelLastPos <= g_excelLastMin))
            if shouldCheckTop {
                hBar := ResolveExcelVerticalScrollbarCached(hWin, hCtrl, mx, my)
                if hBar {
                    g_excelLastQueryMs := now
                    if QueryExcelScrollbarInfo(hBar, &sPos, &sMin, &sMax, &sPage) {
                        g_excelLastPos := sPos
                        g_excelLastMin := sMin
                        if (sPos <= sMin) {
                            StopScrollMomentum()
                            return
                        }
                    }
                }
            }
        }
        ; The hovered window can disappear before its bounds are read.
        if !GetWindowBounds(hWin, &wL, &wT, &wR, &wB) {
            StopScrollMomentum()
            return
        }

        delta := (g_lastTick >= 0.0) ? (now - g_lastTick) : -1.0
        if (delta < 0.0)
            delta := -1.0
        g_lastTick := now

        ; Only invalidate in-flight AnimateScroll frames when switching windows, apps, or
        ; scroll direction — never on same-window, same-direction rapid notches (otherwise
        ; fast spinning drops frames whose debt chunk was already subtracted).
        contextChanged := (hWin != g_srcWin || g_activeApp != g_previousApp || dir != g_dir)
        if contextChanged
            g_gen++

        if (g_activeApp != g_previousApp) {
            g_debt := 0.0
            g_subDelta := 0.0
            g_combo := 1.0
            g_velocity := 0.0
            delta := -1.0
            ResetExcelScrollTracking()
            g_previousApp := g_activeApp
        }
        baseNotches := settings["baseNotches"]
        maxNotches := settings["maxNotches"]
        comboStep := settings["comboStep"]
        maxCombo := settings["maxCombo"]
        comboWindow := settings["comboWindow"]
        frameMs := settings["frameMs"]
        velInfluence := settings["velInfluence"]
        velSmoothing := settings["velSmoothing"]
        velCap := settings["velCap"]
        velTimeout := settings["velTimeout"]
        g_activeFriction := settings["friction"]
        g_activeMinDebt := settings["minDebt"]

        ; AnimateScroll uses the window bounds to track the target across focus changes.
        g_srcWin := hWin
        g_srcX   := mx
        g_srcY   := my
        g_srcL := wL
        g_srcT := wT
        g_srcR := wR
        g_srcB := wB

        ; Direction reversal → kill momentum immediately
        if (dir != g_dir) {
            g_debt     := 0.0
            g_subDelta := 0.0
            g_combo    := 1.0
            g_velocity := 0.0
            delta      := -1.0
            ResetExcelScrollTracking()
        }
        g_dir := dir

        ; Combo build (delta >= 0 handles sub-ms / same-tick fast spins without resetting)
        if (delta >= 0.0 && delta < comboWindow)
            g_combo := Min(g_combo + comboStep, maxCombo)
        else
            g_combo := 1.0

        ; Velocity tracking (clamped so burst events cannot poison velocity memory)
        g_velocity := ComputeClampedVelocity(g_velocity, delta, velSmoothing, velCap, velTimeout)

        ; Budget calculation
        velContrib := Min(g_velocity, velCap)
        budget     := baseNotches * g_combo * (1.0 + velContrib * velInfluence)
        budget     := Min(budget, maxNotches)

        ; LAYER 1 already passed the physical notch(es) natively through WH_MOUSE_LL.
        ; Remaining budget goes into debt for smooth animation (Layer 2), capped to prevent runaway.
        extraNotches := Max((budget - 1.0) * notches, 0.0)
        g_debt := Min(g_debt + extraNotches, MaxDebtForNotches(maxNotches))

        ; Reuse a running timer so rapid wheel events cannot postpone the next frame.
        if g_debt > g_activeMinDebt {
            if !g_timer || g_timerPeriod != frameMs {
                SetTimer(AnimateScroll, frameMs)
                g_timerPeriod := frameMs
            }
            g_timer := true
        }
    } finally {
        Critical(previousCritical)
    }
}

; =====================================================================
;  AnimateScroll — timer: drains debt via fractional OS wheel input
; =====================================================================
AnimateScroll() {
    global g_debt, g_subDelta, g_dir, g_timer, g_timerPeriod, g_srcL, g_srcT, g_srcR, g_srcB, g_gen, g_hookGen
    global g_activeApp, g_disabledApps, g_activeFriction, g_activeMinDebt, g_lastFrameMs
    global g_excelLastPos, g_excelLastMin, g_excelLastQueryMs
    global EXCEL_FAR_TOP_PX, EXCEL_FAR_POLL_MS, EXCEL_NEAR_TOP_PX
    global WHEEL_DELTA, MAX_FRAME_WHEEL_DELTA

    shouldSend := false
    signedDelta := 0
    myGen := 0
    myHookGen := 0
    cx := 0
    cy := 0
    curWin := 0
    curCtrl := 0
    excelBarHwnd := 0
    excelQueryNeeded := false
    nowMs := GetPreciseMs()

    previousCritical := A_IsCritical
    Critical("On")
    try {
        myGen := g_gen
        myHookGen := g_hookGen

        ; Stop momentum immediately if the user presses a modifier or navigation key.
        if (HasModifierKeyDown() || HasNavigationKeyDown()) {
            StopScrollMomentum()
            return
        }

        ; Get current cursor position, top-level window, and child control HWND under cursor
        ; via lightweight Win32 calls (avoids EnumChildWindows overhead on the WH_MOUSE_LL thread).
        if !GetCursorWindowInfo(&cx, &cy, &curWin, &curCtrl) {
            StopScrollMomentum()
            return
        }

        ; Cursor left the original window — kill momentum.
        if (cx < g_srcL || cx >= g_srcR || cy < g_srcT || cy >= g_srcB) {
            StopScrollMomentum()
            return
        }

        ; Stop if another application (or a disabled application) came under the cursor.
        curApp := GetWindowProcessNameCached(curWin)
        if (curApp != g_activeApp || g_disabledApps.Has(curApp)) {
            StopScrollMomentum()
            return
        }

        if (g_debt < g_activeMinDebt) {
            StopAnimationTimer()
            return
        }

        ; Decide whether to refresh Excel's top-boundary position outside Critical("On").
        excelQueryOk := false
        sPos := 0
        sMin := 0
        sMax := 0
        sPage := 0
        if (g_activeApp = "excel.exe" && g_dir > 0) {
            if (g_excelLastPos < 0 || g_excelLastPos <= EXCEL_FAR_TOP_PX || (nowMs - g_excelLastQueryMs >= EXCEL_FAR_POLL_MS)) {
                excelBarHwnd := ResolveExcelVerticalScrollbarCached(curWin, curCtrl, cx, cy)
                if excelBarHwnd {
                    g_excelLastQueryMs := nowMs
                    excelQueryNeeded := true
                }
            }
        }

        ; Run cross-process Excel scrollbar query outside Critical("On") with a 2 ms timeout
        ; so WH_MOUSE_LL never stalls while Excel is busy painting during fast scrolling.
        if excelQueryNeeded {
            Critical(previousCritical)
            excelQueryOk := QueryExcelScrollbarInfo(excelBarHwnd, &sPos, &sMin, &sMax, &sPage)
            Critical("On")
            if (!g_timer || g_gen != myGen || g_hookGen != myHookGen)
                return
            if (g_debt < g_activeMinDebt) {
                StopAnimationTimer()
                return
            }
        }

        excelRemainingPx := -1
        if (g_activeApp = "excel.exe" && g_dir > 0) {
            if excelQueryOk {
                g_excelLastPos := sPos
                g_excelLastMin := sMin
                if (sPos <= sMin) {
                    StopScrollMomentum()
                    return
                }
                excelRemainingPx := sPos - sMin
            } else if (g_excelLastPos >= 0) {
                excelRemainingPx := Max(g_excelLastPos - g_excelLastMin, 0)
            }
        }

        ; Normalize exponential decay to actual elapsed frame time so Windows' 10 ms / 21 ms
        ; timer jitter produces smooth, constant scroll velocity instead of frame-to-frame spikes.
        frameNowMs := GetPreciseMs()
        refMs := Max(Float(g_timerPeriod), 15.625)
        if (g_lastFrameMs >= 0.0) {
            dtMs := frameNowMs - g_lastFrameMs
            if (dtMs < 4.0)
                dtMs := 4.0
            else if (dtMs > refMs * 2.5)
                dtMs := refMs * 2.5
        } else {
            dtMs := refMs
        }
        g_lastFrameMs := frameNowMs

        frameDecay := g_activeFriction ** (dtMs / refMs)
        chunk := g_debt * (1.0 - frameDecay)
        g_debt -= chunk

        exactDelta := chunk * WHEEL_DELTA + g_subDelta
        wheelDelta := Integer(Floor(exactDelta))
        g_subDelta := exactDelta - wheelDelta

        if (wheelDelta < 1) {
            if (g_debt < g_activeMinDebt)
                StopAnimationTimer()
            return
        }

        if (wheelDelta > MAX_FRAME_WHEEL_DELTA)
            wheelDelta := MAX_FRAME_WHEEL_DELTA

        ; Gently taper only in the final rows before Excel Row 1 so fast upward scrolling
        ; remains unthrottled in mid-sheet while avoiding overscroll backlog at the top.
        if (excelRemainingPx >= 0 && excelRemainingPx < EXCEL_NEAR_TOP_PX) {
            maxNearTopDelta := Max(Integer(Round(excelRemainingPx * 2.0)), 24)
            if (wheelDelta > maxNearTopDelta) {
                wheelDelta := maxNearTopDelta
                g_subDelta := 0.0
            }
        }

        ; Stale frame — bail before injecting anything
        if (g_gen != myGen || g_hookGen != myHookGen)
            return

        signedDelta := g_dir > 0 ? wheelDelta : -wheelDelta
        shouldSend := true
    } finally {
        Critical(previousCritical)
    }

    if !shouldSend
        return

    ; Re-check generation, hook state, and modifier keys right before OS-level SendInput so a
    ; click, reversal, or Ctrl press arriving after releasing Critical cannot leak.
    if (g_gen != myGen || g_hookGen != myHookGen)
        return
    if HasModifierKeyDown() {
        StopScrollMomentum()
        return
    }

    ; LAYER 2: Send fractional wheel delta through Windows' native SendInput pipeline
    ; (marked LLMHF_INJECTED + INJECTED_WHEEL_TAG so LowLevelMouseProc ignores it).
    ; Fall back to PostMessageW on an enabled same-process target only if SendInput fails.
    if !SendWheelInput(signedDelta) {
        targetHwnd := ResolvePostMessageTarget(curWin, curCtrl)
        posted := PostWheelMsg(targetHwnd, signedDelta, cx, cy)
        if (!posted && targetHwnd != curWin)
            posted := PostWheelMsg(curWin, signedDelta, cx, cy)
        if !posted {
            previousCritical := A_IsCritical
            Critical("On")
            try {
                if (g_gen = myGen)
                    StopAnimationTimer()
            } finally {
                Critical(previousCritical)
            }
        }
    }
}

; =====================================================================
;  Tray menu
; =====================================================================
A_TrayMenu.Add(L("Settings...", "設定..."), ShowSettings)
A_TrayMenu.Default := L("Settings...", "設定...")
g_pauseMenuLabel := L("Pause acceleration", "加速を一時停止")
A_TrayMenu.Add(g_pauseMenuLabel, TogglePause)
A_TrayMenu.Add()
A_TrayMenu.Add(L("Reload Config", "設定を再読み込み"), (*) => ReloadConfig())
A_TrayMenu.Add(L("Edit Config", "設定ファイルを編集"), (*) => Run("notepad.exe `"" g_ini "`""))
A_TrayMenu.Add()
languageMenu := Menu()
autoLanguageLabel := L("Automatic (Windows setting)", "自動（Windows の設定）")
japaneseLanguageLabel := L("Japanese", "日本語")
englishLanguageLabel := L("English", "英語")
languageMenu.Add(autoLanguageLabel, SetLanguageMode.Bind("auto"))
languageMenu.Add(japaneseLanguageLabel, SetLanguageMode.Bind("ja"))
languageMenu.Add(englishLanguageLabel, SetLanguageMode.Bind("en"))
selectedLanguageLabel := g_languageMode = "ja" ? japaneseLanguageLabel
    : g_languageMode = "en" ? englishLanguageLabel : autoLanguageLabel
languageMenu.Check(selectedLanguageLabel)
A_TrayMenu.Add(L("Language", "言語"), languageMenu)
A_TrayMenu.Add()
A_TrayMenu.Add(L("Reload Script", "スクリプトを再起動"), (*) => Reload())
A_TrayMenu.Add(L("Exit", "終了"), (*) => ExitApp())

; =====================================================================
;  Low-level wheel hook registration
; =====================================================================
OnMessage(WM_APP_WHEEL, OnWheelMessage)
OnMessage(WM_APP_STOP_MOMENTUM, OnStopMomentumMessage)
OnExit(UninstallWheelHook)
if !InstallWheelHook() {
    MsgBox(L("Failed to install the mouse wheel hook.", "マウスホイールフックの登録に失敗しました。"), "Smooth Scroll", "Iconx")
    ExitApp(1)
}
SetTimer(MaintainWheelHook, 15000)
SetTimer(NotifyConflictingScrollApps, -1500)

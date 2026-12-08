# VelaOS LVGL Lua & `dataman` Reference

Engineering notes for building reliable, low-power Lua watchfaces (`Shape="34"`) on Xiaomi Smart Band 9 / 10 / 11.

---

## 1. Runtime Capabilities and Constraints

- **No Lua API for launching system apps:** `navigator` exposes only `navigator.finish()` and `activity` only exposes `activity.isShown`. Native app launch taps must be placed as `Sec[9]` entries in `Sec[0]` above the Lua layer, with `CLICKABLE` cleared and `EVENT_BUBBLE` enabled on all LVGL objects.
- **AOD does not run Lua:** Always-On Display screens only support native static/numeric widgets (`Shape="30"` and `Shape="32"`).
- **Multi-style customization via `0x1E |= 0x02`:** Since native `Sec[8]` style options do not pass parameters into a single Lua script, multi-style Lua watchfaces pack multiple `Face[i]` definitions (`main.lua`, `s1.lua`..`s4.lua`) that share one core module (`aero_core.lua`) via `SCRIPT_PATH`.
- **Math compatibility:** Embedded Lua 5.3/5.4 builds may omit `math.exp`. Prefer `2.718281828 ^ x` and integer division `//`.
- **Global lifecycle callbacks:** Define `pageOnResume()`, `pageOnPause()`, and `ScreenStateChangedCB(pre, now, _)` as global functions (without `local`).

---

## 2. `dataman` Fixed-Point Decoding & Sentinel Filtering

All numeric values from `dataman` are scaled by **256** (`val // 256` for integers, `val / 256` for fixed-point values). Unmeasured sensors return `INT32_MAX` (`0x7FFFFFFF`) or negative sentinels—always validate before updating UI labels:

```lua
local function decodeInt(val, minV, maxV)
    if type(val) ~= "number" then return nil end
    if val < 0 or val >= 0x7FFF0000 then return nil end
    local v = val // 256
    if v < minV or v > maxV then return nil end
    return v
end
```

Subscribe with `pcall(dataman.subscribe, key, root, fn)` and perform an initial `pcall(dataman.get, key)` read if `dataman.get` is available.

### Verified `dataman` Keys (Smart Band 10/11)

- **Time & Date:** `timeHour`, `timeMinute`, `timeSecond`, `timeCentiSecond`, `dateYear`, `dateMonth`, `dateDay`, `dateWeek` (`0` = Sun .. `6` = Sat), `miscIs24H`, `miscIsAM`, `miscIsPM`
- **System:** `systemStatusBattery` (`0..100`), `systemStatusCharge`, `systemStatusBluetooth`, `systemStatusDisturb`, `systemStatusScreenLock`
- **Activity:** `healthStepCount`, `healthStepProgress`, `healthStepKiloMeter`, `healthCalorie` (`healthCalorieValue`), `healthCalorieProgress`, `healthStandCount`, `healthStandProgress`, `healthExerciseDuration`, `healthExerciseProgress`, `healthEnergyConsumed`
- **Heart Rate & SpO2:** `healthHeartRate`, `healthHeartRateMin`, `healthHeartRateMax`, `healthHeartRateZone`, `healthOxygenSpO2`
- **Stress:** Use **`healthPressureIndex`** (`0..100`) as the primary key (with `healthStress` only as a passive fallback).
- **Sleep & Recovery:** `healthSleepDuration`, `healthSleepDurationMinute`, `healthSleepScore`, `healthSleepTargetProgress`, `healthSleepQuality` (`1..4`), `healthMiscRecoveryTime`, `healthMiscTodayVitalityValue`, `healthMiscSevenDaysVitalityValue`, `healthMiscRunPowerIndex`, plus optional `pcall` probes for `healthSleepHRV` and `healthSleepTarget`.
  - *Sleep duration quirk:* Some firmware builds report integer hours in `healthSleepDuration` and remaining minutes in `healthSleepDurationMinute`, while others report total minutes (`> 24`) or fractional hours directly in `healthSleepDuration`. Handle both forms cleanly.
- **Weather:** `weatherCurrentTemperature`, `weatherCurrentTemperatureFahrenheit`, `weatherCurrentWeather`, `weatherCurrentHumidity`, `weatherCurrentUVIndex`, `weatherCurrentAirQualityIndex`, `weatherCurrentChanceOfRain`, `weatherCurrentPressure`, `weatherCurrentSunRiseHour`/`Minute`, `weatherCurrentSunSetHour`/`Minute`

---

## 3. Power & Rendering Optimizations

1. **Zero polling timers:** Drive updates exclusively from `dataman.subscribe`.
2. **Background UI gate (`screenOn`):** On `pageOnPause()` / `ScreenStateChangedCB`, set `state.screenOn = false`. Keep updating in-memory sensor state in callbacks, skip `:set(...)` calls while off-screen, and flush once on `pageOnResume()`.
3. **LVGL property cache:** Cache `lastText[obj]`, `lastSrc[obj]`, and `lastW[obj]` so unchanged values never trigger LVGL layout recalculations.
4. **Pre-rendered glossy layers + lightweight overlays:** Render static glass gradients and reflections to compact PNG assets via headless Chrome, and use simple colored `lvgl.Object` fills behind translucent glass overlay PNGs for smooth dynamic progress bars.
5. **$C^1$ smoothstep math:** Avoid abrupt threshold jumps (`if hour >= 13 ...`) by using $t^2(3 - 2t)$ interpolation across continuous intervals.

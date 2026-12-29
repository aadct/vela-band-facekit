-- Aero / Stealth B&W / Adaptive HP Core Engine for Xiaomi Smart Band 11 (212x520, R=106, VelaOS / LVGL Lua)
-- Morning forecast HP (3d/7d history + 7d vitality) -> daytime awake drain -> step pace penalty -> real heal

return function(presetSlots, themeMode)
    local lvgl = require("lvgl")
    local ok_dm, dataman = pcall(require, "dataman")
    local THEME_MODE = (themeMode == "bw" or themeMode == "adaptive") and themeMode or "aero"

    local DIR = SCRIPT_PATH or ""
    local function asset(name)
        return DIR .. name
    end

    local SW = lvgl.HOR_RES and lvgl.HOR_RES() or 212
    local SH = lvgl.VER_RES and lvgl.VER_RES() or 520

    local WEEK_RU = { "ВС", "ПН", "ВТ", "СР", "ЧТ", "ПТ", "СБ" }
    local TOP_LEFT = lvgl.ALIGN.TOP_LEFT
    local TOP_MID = lvgl.ALIGN.TOP_MID

    local slots = {
        (presetSlots and presetSlots[1]) or "hr",
        (presetSlots and presetSlots[2]) or "spo2",
        (presetSlots and presetSlots[3]) or "steps",
    }

    local MOVE_WINDOW_SEC = 180
    local REST_COOLDOWN_SEC = 120
    local HP_RECALC_MIN_GAP_SEC = 2
    local HP_BG_MIN_GAP_SEC = 10
    local HP_TAU_SEC = 480
    local HP_MAX_RATE_PER_SEC = 0.025
    local REST_HR_TAU_SEC = 180
    local BOOT_SETTLE_SEC = 6

    local fontCache = {}
    local function font(size)
        if fontCache[size] ~= nil then return fontCache[size] or nil end
        local tries = {
            function() return lvgl.Font("MiSans-Demibold", size, "normal") end,
            function() return lvgl.Font("MiSans-Demibold", size) end,
            function() return lvgl.Font("MiSans-Regular", size, "normal") end,
            function() return lvgl.Font("MiSans-Demibold", 24, "normal") end,
        }
        for _, fn in ipairs(tries) do
            local ok, f = pcall(fn)
            if ok and f then
                fontCache[size] = f
                return f
            end
        end
        fontCache[size] = false
        return nil
    end

    local state = {
        hour = nil,
        minute = nil,
        second = nil,
        month = nil,
        day = nil,
        week = nil,
        battery = nil,
        charging = 0,
        sleepScore = nil,
        sleepDurH = nil,
        sleepDurM = nil,
        sleepProgress = nil,
        sleepQuality = nil,
        sleepHRV = nil,
        sleepTarget = nil,
        stand = 0,
        standProgress = nil,
        hr = nil,
        hrTs = 0,
        hrMin = nil,
        stress = nil,
        stressTs = 0,
        calories = nil,
        calProgress = nil,
        spo2 = nil,
        steps = 0,
        stepProgress = nil,
        exerciseMin = nil,
        recoveryHours = nil,
        vitalityToday = nil,
        vitality7d = nil,
        wakeHour = nil,
        lastSleepDay = nil,
        hist = {},
        histLoaded = false,
        lastHistSaveSec = -9999,
        prevSteps = nil,
        moveLog = {},
        lastMoveTs = -9999,
        restHr = nil,
        bootTs = 0,
        hpSmooth = nil,
        lastSmoothTs = 0,
        hpSettled = false,
        hadSleep = false,
        lastSleepPct = nil,
        sleepSettleUntil = 0,
        lastTod = nil,
        monoSec = 0,
        hp = 60,
        hpStart = 65,
        targetHp = 60,
        sleepTxt = "Сон --",
        isNight = (THEME_MODE == "bw"),
        screenOn = true,
        lastHpSec = -1,
    }

    local function nowSec()
        if os and type(os.time) == "function" then
            local ok_t, t = pcall(os.time)
            if ok_t and type(t) == "number" and t > 0 then
                return t
            end
        end
        if state.hour and state.minute then
            local tod = state.hour * 3600 + state.minute * 60 + (state.second or 0)
            if state.lastTod ~= nil then
                local d = tod - state.lastTod
                if d < -43200 then d = d + 86400 end
                if d > 0 then state.monoSec = state.monoSec + d end
            elseif state.monoSec == 0 then
                state.monoSec = 1
            end
            state.lastTod = tod
            return state.monoSec
        end
        return 0
    end

    local function recentStepCount(ts)
        if ts <= 0 then return 0 end
        while #state.moveLog > 0 and ((ts - state.moveLog[1].t) > MOVE_WINDOW_SEC or state.moveLog[1].t > ts or #state.moveLog > 120) do
            table.remove(state.moveLog, 1)
        end
        local sum = 0
        for _, e in ipairs(state.moveLog) do sum = sum + e.d end
        return sum
    end

    local function expDecay(dt, tau)
        if dt <= 0 or tau <= 0 then return 0 end
        local ratio = dt / tau
        if ratio >= 30 then return 1 end
        return 1 - (2.718281828 ^ (-ratio))
    end

    local function clamp(v, lo, hi)
        if v < lo then return lo end
        if v > hi then return hi end
        return v
    end

    -- Smooth C1 curve: 0 for x <= a, smoothly rises to 1 for x >= b (zero threshold jump)
    local function smoothstep(x, a, b)
        if a == b then return (x >= b) and 1 or 0 end
        local t = clamp((x - a) / (b - a), 0, 1)
        return t * t * (3 - 2 * t)
    end

    local function decodeInt(val, minV, maxV)
        if type(val) ~= "number" then return nil end
        if val < 0 or val >= 0x7FFF0000 then return nil end
        local v = val // 256
        if v < minV or v > maxV then return nil end
        return v
    end

    local function decodeFixed(val, minV, maxV)
        if type(val) ~= "number" then return nil end
        if val < 0 or val >= 0x7FFF0000 then return nil end
        local v = val / 256
        if v < minV or v > maxV then return nil end
        return v
    end

    local function formatSteps(n)
        local s = tostring(math.floor(n))
        if #s > 3 then
            return s:sub(1, #s - 3) .. " " .. s:sub(#s - 2)
        end
        return s
    end

    local QUALITY_PCT = { [1] = 30, [2] = 60, [3] = 82, [4] = 95 }
    local QUALITY_TXT = { [1] = "плох", [2] = "норм", [3] = "хор", [4] = "отл" }

    local function loadHistory()
        if state.histLoaded then return end
        state.histLoaded = true
        if not io or type(io.open) ~= "function" then return end
        local ok_f, f = pcall(io.open, DIR .. "hp_hist.dat", "r")
        if not ok_f or not f then return end
        local ok_read, content = pcall(function()
            local c = f:read("*a")
            f:close()
            return c
        end)
        if not ok_read or type(content) ~= "string" then return end
        for line in content:gmatch("[^\r\n]+") do
            local dk, sm, st, wh = line:match("^(%d+),(%d+),(%d+),([%d%.]+)$")
            if dk then
                state.hist[#state.hist + 1] = {
                    day = tonumber(dk),
                    sleepMin = tonumber(sm),
                    steps = tonumber(st),
                    wakeHour = tonumber(wh),
                }
            end
        end
    end

    local function saveHistory(ts)
        if not io or type(io.open) ~= "function" then return end
        if ts > 0 and (ts - state.lastHistSaveSec) < 600 then return end
        state.lastHistSaveSec = ts
        local ok_f, f = pcall(io.open, DIR .. "hp_hist.dat", "w")
        if not ok_f or not f then return end
        pcall(function()
            for _, item in ipairs(state.hist) do
                f:write(string.format("%d,%d,%d,%.2f\n", item.day or 0, item.sleepMin or 0, item.steps or 0, item.wakeHour or 7.5))
            end
            f:close()
        end)
    end

    local function recordDaySnapshot(durMins, ts)
        if not state.month or not state.day then return end
        loadHistory()
        local dk = state.month * 100 + state.day
        local found = nil
        for _, item in ipairs(state.hist) do
            if item.day == dk then found = item; break end
        end
        if not found then
            found = { day = dk, sleepMin = durMins or 0, steps = state.steps or 0, wakeHour = state.wakeHour or 0 }
            state.hist[#state.hist + 1] = found
            while #state.hist > 8 do
                table.remove(state.hist, 1)
            end
        else
            if durMins and durMins > 0 then found.sleepMin = durMins end
            if state.steps and state.steps > found.steps then found.steps = state.steps end
            if state.wakeHour and state.wakeHour > 0 then found.wakeHour = state.wakeHour end
        end
        saveHistory(ts)
    end

    local function resolveSleep()
        local durMins = nil
        if state.sleepDurH ~= nil or state.sleepDurM ~= nil then
            local dh = state.sleepDurH or 0
            local hasFrac = math.abs(dh - math.floor(dh)) > 0.02
            if dh > 24 then
                durMins = math.floor(dh + 0.5)
            elseif state.sleepDurM ~= nil and not hasFrac then
                durMins = math.floor(dh) * 60 + state.sleepDurM
            else
                durMins = math.floor(dh * 60 + 0.5)
            end
            if durMins <= 0 then durMins = nil end
        end

        local targetH = math.max(9, state.sleepTarget or 9)
        local normTarget = math.max(540, targetH * 60)
        local durPct = durMins and clamp((durMins / normTarget) * 100, 0, 105) or nil
        local scorePct = state.sleepScore

        local effPct = nil
        if durPct and scorePct then
            effPct = math.min(durPct, durPct * 0.80 + scorePct * 0.20)
        elseif durPct then
            effPct = durPct
        elseif scorePct then
            effPct = scorePct
        elseif state.sleepProgress then
            effPct = state.sleepProgress
        elseif state.sleepQuality then
            effPct = QUALITY_PCT[state.sleepQuality]
        end

        local txt = "Сон --"
        if durMins then
            local h, m = durMins // 60, durMins % 60
            if h > 0 and m > 0 then
                txt = string.format("Сон %dч %02dм", h, m)
            elseif h > 0 then
                txt = string.format("Сон %dч", h)
            else
                txt = string.format("Сон %dм", m)
            end
        elseif state.sleepScore or state.sleepProgress then
            txt = string.format("Сон %d%%", math.floor(effPct + 0.5))
        elseif state.sleepQuality and QUALITY_TXT[state.sleepQuality] then
            txt = "Сон " .. QUALITY_TXT[state.sleepQuality]
        end
        return effPct, durMins, txt
    end

    local function computeHP(sleepPct, durMins, ts, dt)
        -- 1) Update resting HR EMA only at genuine rest so movement never spikes resting baseline
        local recent3m = recentStepCount(ts)
        if recent3m >= 15 and ts > 0 then
            state.lastMoveTs = ts
        end
        local restHrBase = state.hrMin and clamp(state.hrMin + 12, 64, 72) or 68
        local isMoving = (recent3m >= 15) or (ts > 0 and (ts - state.lastMoveTs) < REST_COOLDOWN_SEC)
        if state.hr then
            if state.restHr == nil then
                state.restHr = state.hr
            elseif ts > 0 and state.bootTs > 0 and (ts - state.bootTs) <= 60 and recent3m >= 25 then
                state.restHr = math.min(state.restHr, restHrBase + 2)
            elseif not isMoving and dt > 0 then
                state.restHr = state.restHr + (state.hr - state.restHr) * expDecay(dt, REST_HR_TAU_SEC)
            end
        end

        -- 2) Record history snapshot and compute 3d/7d sleep debt & 7d load adjustment
        recordDaySnapshot(durMins, ts)
        local curDk = (state.month and state.day) and (state.month * 100 + state.day) or -1
        local prevItems = {}
        for _, item in ipairs(state.hist) do
            if item.day == curDk and state.wakeHour == nil and item.wakeHour and item.wakeHour >= 4.0 and item.wakeHour <= 13.5 then
                state.wakeHour = item.wakeHour
                state.lastSleepDay = curDk
            end
            if item.day ~= curDk and item.sleepMin and item.sleepMin > 0 then
                prevItems[#prevItems + 1] = item
            end
        end
        local debt3d, debt7d = 0, 0
        local pCount = #prevItems
        for i = math.max(1, pCount - 2), pCount do
            if prevItems[i] then
                debt3d = debt3d + math.max(0, 480 - prevItems[i].sleepMin)
            end
        end
        for i = math.max(1, pCount - 6), pCount do
            if prevItems[i] then
                local diff = 480 - prevItems[i].sleepMin
                if diff >= 0 then
                    debt7d = debt7d + diff
                else
                    debt7d = math.max(0, debt7d + diff * 0.7)
                end
            end
        end
        local tonightSurplus = (durMins and durMins > 480) and (durMins - 480) or 0
        debt3d = math.max(0, debt3d - tonightSurplus * 1.4)
        debt7d = math.max(0, debt7d - tonightSurplus * 1.0)
        local debtPen = clamp((debt3d / 180) * 10.0 + (debt7d / 360) * 6.0, 0, 16)

        -- 3) Morning starting HP (Sleep curve calibrated to 9h target + 3d/7d debt + autonomic baselines)
        local morningBase
        if sleepPct ~= nil then
            local r = clamp(sleepPct / 100, 0, 1.02)
            morningBase = 10 + 88 * (r ^ 2.4)
        else
            morningBase = 55
        end
        local minHrPen = state.hrMin and (10 * smoothstep(state.hrMin, 58, 76)) or 0
        local recoveryPen = state.recoveryHours and (10 * smoothstep(state.recoveryHours, 0, 36)) or 0
        local hrvAdj = (state.sleepHRV == 1) and -6 or ((state.sleepHRV == 3) and 3 or 0)
        local qualPenalty = (state.sleepQuality == 1) and 5 or 0
        local vit7Pen = (state.vitality7d and state.vitality7d > 75 and sleepPct and sleepPct < 88)
            and (3.5 * smoothstep(state.vitality7d, 75, 110)) or 0

        local sleepCap = 100
        if sleepPct ~= nil then
            sleepCap = 44 + 56 * smoothstep(sleepPct, 62, 92)
        end
        local hpStart = clamp(
            math.min(morningBase + hrvAdj - debtPen - minHrPen - recoveryPen - qualPenalty - vit7Pen, sleepCap),
            15, 100
        )
        state.hpStart = math.floor(hpStart + 0.5)

        -- 4) Wake time & hours awake calculation
        local dayHour = (state.hour ~= nil) and (state.hour + (state.minute or 0) / 60) or 12.0
        if curDk > 0 and durMins and durMins > 0 and state.lastSleepDay ~= curDk and dayHour >= 5.0 and dayHour <= 13.5 then
            state.lastSleepDay = curDk
            local alreadyAwake = (state.stand and state.stand >= 2) or (state.steps and state.steps >= 150)
            local isBootRead = (ts <= 0) or (state.bootTs <= 0) or ((ts - state.bootTs) <= 20)
            if isBootRead and (alreadyAwake or dayHour >= 9.5) then
                local estWake = dayHour - math.max(state.stand or 0, 2.0)
                state.wakeHour = clamp(math.min(estWake, 8.0), 5.5, dayHour - 1.0)
            else
                state.wakeHour = dayHour
            end
        end
        local wakeH = state.wakeHour or 7.5
        local evalHour = dayHour
        if dayHour < 5.0 and wakeH >= 5.0 then
            evalHour = 24.0 + dayHour
        end
        local hoursAwake = clamp(evalHour - wakeH, 0, 18.5)

        -- 5) Adaptive daily step forecast & hourly pace expectation
        local baseSteps = 8800
        if state.stepProgress and state.stepProgress >= 8 and state.steps >= 400 then
            baseSteps = clamp(state.steps / (state.stepProgress / 100), 6500, 13000)
        elseif #prevItems >= 3 then
            local sumS, cntS = 0, 0
            for i = math.max(1, #prevItems - 6), #prevItems do
                if prevItems[i].steps and prevItems[i].steps > 500 then
                    sumS = sumS + prevItems[i].steps
                    cntS = cntS + 1
                end
            end
            if cntS >= 2 then baseSteps = clamp(sumS / cntS, 7200, 11800) end
        end
        local scale = 1.0
        if hpStart < 72 then
            scale = scale - clamp((72 - hpStart) * 0.0065, 0, 0.16)
        end
        local planSteps = clamp(baseSteps * scale, 5800, 12500)
        local paceProg = smoothstep(evalHour, wakeH + 0.8, 22.2)
        local standProg = smoothstep(evalHour, wakeH + 0.8, 21.8)
        local expSteps = planSteps * paceProg
        local expStand = 10 * standProg

        -- 6) Daytime drain, pace-deficit penalty, strain penalties, and real heal (strict morning ceiling)
        local daySpan = 15.5
        local fullDayDrain = hpStart * 0.44 + 8.5 + 3.0 * (1 - clamp((hpStart - 45) / 40, 0, 1))
        local awakeDrain = hoursAwake * (fullDayDrain / daySpan)

        local ramp = smoothstep(hoursAwake, 1.5, 4.0)
        local stepDef = (expSteps > 400) and clamp((expSteps - state.steps) / math.max(expSteps, 1200), 0, 1) or 0
        local standDef = (expStand > 1.5) and clamp((expStand - state.stand) / math.max(expStand, 3), 0, 1) or 0
        local pacePen = (9.5 * stepDef + 3.5 * standDef) * ramp

        local hrRestPen = 0
        if state.restHr and state.restHr > restHrBase then
            hrRestPen = 10 * smoothstep(state.restHr, restHrBase, restHrBase + 26) * smoothstep(hoursAwake, 1.0, 4.0)
        end
        local loadWeight = smoothstep(recent3m, 15, 60)
        local hrLoadPen = 0
        if state.hr and state.hr > 155 then
            hrLoadPen = 12 * smoothstep(state.hr, 155, 190) * loadWeight
        end
        if state.steps > planSteps * 1.45 then
            hrLoadPen = hrLoadPen + clamp((state.steps / planSteps - 1.45) * 12, 0, 7) * smoothstep(hoursAwake, 2.0, 6.0)
        end

        local stressPen, calmHeal = 0, 0
        if state.stress then
            local ageWeight = 1
            if ts > 0 and state.stressTs > 0 and ts > state.stressTs then
                ageWeight = 1 - smoothstep(ts - state.stressTs, 3600, 7200)
            end
            stressPen = 11 * smoothstep(state.stress, 32, 85) * ageWeight * smoothstep(hoursAwake, 1.0, 5.0)
            if state.stress < 28 then
                calmHeal = 2.2 * smoothstep(28 - state.stress, 0, 12) * ageWeight * smoothstep(hoursAwake, 2.0, 6.0)
            end
        end

        local spo2Pen = (state.spo2 and state.spo2 < 94)
            and (10 * (1 - smoothstep(state.spo2, 89, 94)) * smoothstep(hoursAwake, 1.0, 4.0)) or 0

        local toneHeal = 3.2 * smoothstep(state.steps / math.max(expSteps, 1000), 0.70, 1.05) * ramp
        if state.steps > planSteps * 1.50 then toneHeal = toneHeal * 0.4 end

        local raw = hpStart - awakeDrain - pacePen - hrRestPen - hrLoadPen - stressPen - spo2Pen + toneHeal + calmHeal
        local ceilHp = hpStart - 1.15 * math.max(0, hoursAwake - 0.5)
        return clamp(math.min(raw, ceilHp), 0, 100)
    end

    local function metricView(id)
        local pfx = state.isNight and "n_" or ""
        if id == "hr" then
            local v = state.hr and tostring(state.hr) or "--"
            return asset(pfx .. "ico_hr.png"), v, "уд/мин", (state.hr and (v .. " уд/мин") or "-- уд/мин")
        elseif id == "spo2" then
            local v = state.spo2 and (tostring(state.spo2) .. "%") or "--%"
            return asset(pfx .. "ico_spo2.png"), v, "SpO2", ("SpO2: " .. v)
        elseif id == "steps" then
            local sv = (state.steps >= 10000) and string.format("%.1fk", state.steps / 1000) or tostring(state.steps)
            return asset(pfx .. "ico_steps.png"), sv, "шагов", (formatSteps(state.steps) .. " шагов")
        elseif id == "calories" then
            local cv = state.calories and tostring(state.calories) or (state.calProgress and (tostring(state.calProgress) .. "%") or "--")
            return asset(pfx .. "ico_cal.png"), cv, "ккал", (state.calories and (tostring(state.calories) .. " ккал") or "-- ккал")
        else -- stress
            local stv = state.stress and tostring(state.stress) or "--"
            return asset(pfx .. "ico_stress.png"), stv, "стресс", ("Стресс: " .. stv)
        end
    end

    -- Explicit static asset literals for pack_face.py dependency verification
    local THEME_SPRITES = {
        day = {
            bg = asset("bg_212x520.png"),
            bat = asset("pill_bat.png"),
            date = asset("pill_date.png"),
            cardTime = asset("card_time.png"),
            secOverlay = asset("sec_bar_overlay.png"),
            pillSec = asset("pill_sec.png"),
            cardHp = asset("card_hp.png"),
            orbs = {
                [0] = asset("orb_hp_0.png"),
                [1] = asset("orb_hp_1.png"),
                [2] = asset("orb_hp_2.png"),
                [3] = asset("orb_hp_3.png"),
                [4] = asset("orb_hp_4.png"),
                [5] = asset("orb_hp_5.png"),
                [6] = asset("orb_hp_6.png"),
                [7] = asset("orb_hp_7.png"),
                [8] = asset("orb_hp_8.png"),
                [9] = asset("orb_hp_9.png"),
            },
            badges = {
                [0] = asset("badge_hp_0.png"),
                [1] = asset("badge_hp_1.png"),
                [2] = asset("badge_hp_2.png"),
                [3] = asset("badge_hp_3.png"),
                [4] = asset("badge_hp_4.png"),
                [5] = asset("badge_hp_5.png"),
                [6] = asset("badge_hp_6.png"),
                [7] = asset("badge_hp_7.png"),
                [8] = asset("badge_hp_8.png"),
                [9] = asset("badge_hp_9.png"),
            },
            hpOverlay = asset("hp_bar_overlay.png"),
            pillSmall = asset("pill_small.png"),
            pillWide = asset("pill_wide.png"),
        },
        night = {
            bg = asset("n_bg_212x520.png"),
            bat = asset("n_pill_bat.png"),
            date = asset("n_pill_date.png"),
            cardTime = asset("n_card_time.png"),
            secOverlay = asset("n_sec_bar_overlay.png"),
            pillSec = asset("n_pill_sec.png"),
            cardHp = asset("n_card_hp.png"),
            orbs = {
                [0] = asset("n_orb_0.png"),
                [1] = asset("n_orb_1.png"),
                [2] = asset("n_orb_2.png"),
                [3] = asset("n_orb_3.png"),
                [4] = asset("n_orb_4.png"),
                [5] = asset("n_orb_5.png"),
                [6] = asset("n_orb_6.png"),
                [7] = asset("n_orb_7.png"),
                [8] = asset("n_orb_8.png"),
                [9] = asset("n_orb_9.png"),
            },
            badges = {
                [0] = asset("n_badge_0.png"),
                [1] = asset("n_badge_1.png"),
                [2] = asset("n_badge_2.png"),
                [3] = asset("n_badge_3.png"),
                [4] = asset("n_badge_4.png"),
                [5] = asset("n_badge_5.png"),
                [6] = asset("n_badge_6.png"),
                [7] = asset("n_badge_7.png"),
                [8] = asset("n_badge_8.png"),
                [9] = asset("n_badge_9.png"),
            },
            hpOverlay = asset("n_hp_bar_overlay.png"),
            pillSmall = asset("n_pill_small.png"),
            pillWide = asset("n_pill_wide.png"),
        },
    }

    local HP_TIERS = {
        [0] = { label = "РАЗРЯД", dayBar = 0xa80b2d, nightBar = 0x464650, nightTxt = 0xa0a0ac }, -- 0..9
        [1] = { label = "КРИТ",   dayBar = 0xd9183f, nightBar = 0x545460, nightTxt = 0xa8a8b4 }, -- 10..19
        [2] = { label = "ТЯЖКО",  dayBar = 0xf53844, nightBar = 0x646470, nightTxt = 0xb2b2be }, -- 20..29
        [3] = { label = "СЛАБО",  dayBar = 0xff5e24, nightBar = 0x757582, nightTxt = 0xbcbcc8 }, -- 30..39
        [4] = { label = "УСТАЛ",  dayBar = 0xff8c1a, nightBar = 0x888894, nightTxt = 0xc4c4d0 }, -- 40..49
        [5] = { label = "СПАД",   dayBar = 0xffbe1c, nightBar = 0x9c9ca8, nightTxt = 0xccccd6 }, -- 50..59
        [6] = { label = "СРЕДНЕ", dayBar = 0xd6d118, nightBar = 0xb2b2be, nightTxt = 0xd6d6e0 }, -- 60..69
        [7] = { label = "ТОНУС",  dayBar = 0x86de24, nightBar = 0xc6c6d2, nightTxt = 0xe0e0ea }, -- 70..79
        [8] = { label = "БОДР",   dayBar = 0x32de64, nightBar = 0xdadce4, nightTxt = 0xeaeaf2 }, -- 80..89
        [9] = { label = "ПИК",    dayBar = 0x10e6b8, nightBar = 0xf0f2f8, nightTxt = 0xffffff }, -- 90..100
    }

    local root = lvgl.Object(nil, {
        w = SW,
        h = SH,
        bg_color = 0x000000,
        bg_opa = lvgl.OPA(100),
        border_width = 0,
        pad_all = 0,
    })
    root:clear_flag(lvgl.FLAG.SCROLLABLE)
    root:clear_flag(lvgl.FLAG.CLICKABLE)
    root:add_flag(lvgl.FLAG.EVENT_BUBBLE)

    local function makePassThrough(obj)
        obj:clear_flag(lvgl.FLAG.CLICKABLE)
        obj:add_flag(lvgl.FLAG.EVENT_BUBBLE)
        return obj
    end

    local function mkLabel(parent, props)
        if props.fontSize then
            local f = font(props.fontSize)
            props.fontSize = nil
            if f then props.text_font = f end
        end
        return makePassThrough(lvgl.Label(parent, props))
    end

    local function mkImage(parent, props)
        return makePassThrough(lvgl.Image(parent, props))
    end

    -- Micro-caches so LVGL never re-layouts/redraws unchanged text, icons, or bar widths
    local cacheText, cacheSrc, cacheW, cacheColor = {}, {}, {}, {}
    local function setTxt(obj, txt)
        if cacheText[obj] ~= txt then
            cacheText[obj] = txt
            obj:set({ text = txt })
        end
    end
    local function setSrc(obj, src)
        if cacheSrc[obj] ~= src then
            cacheSrc[obj] = src
            obj:set({ src = src })
        end
    end
    local function setW(obj, w)
        if cacheW[obj] ~= w then
            cacheW[obj] = w
            obj:set({ w = w })
        end
    end
    local function setTxtColor(obj, col)
        if obj and cacheColor[obj] ~= col then
            cacheColor[obj] = col
            obj:set({ text_color = col })
        end
    end

    local ui = {}
    local lastTier = -1
    local appliedTheme = nil

    local function shouldBeNight()
        if THEME_MODE == "bw" then return true end
        if THEME_MODE == "aero" then return false end
        if state.hour == nil then return false end
        return (state.hour >= 22 or state.hour < 7)
    end

    local function applyTheme(force)
        if not ui.bg then return end
        local wantNight = shouldBeNight()
        state.isNight = wantNight
        if not force and appliedTheme == wantNight then return end
        appliedTheme = wantNight
        lastTier = -1

        local sp = wantNight and THEME_SPRITES.night or THEME_SPRITES.day
        setSrc(ui.bg, sp.bg)
        setSrc(ui.batPill, sp.bat)
        setSrc(ui.datePill, sp.date)
        setSrc(ui.timeCard, sp.cardTime)
        setSrc(ui.secOverlay, sp.secOverlay)
        setSrc(ui.secPill, sp.pillSec)
        setSrc(ui.hpCard, sp.cardHp)
        setSrc(ui.hpBarOverlay, sp.hpOverlay)
        setSrc(ui.s1Bg, sp.pillSmall)
        setSrc(ui.s2Bg, sp.pillSmall)
        setSrc(ui.s3Bg, sp.pillWide)

        if wantNight then
            root:set({ bg_color = 0x000000 })
            ui.secTrack:set({ bg_color = 0x16161a, bg_opa = lvgl.OPA(100) })
            ui.secFill:set({ bg_color = 0x6e6e78 })
            ui.hpBarBg:set({ bg_color = 0x121216, bg_opa = lvgl.OPA(100) })
            setTxtColor(ui.batLbl, 0x787882)
            setTxtColor(ui.dateLbl, 0x787882)
            setTxtColor(ui.timeLbl, 0xffffff)
            setTxtColor(ui.secLbl, 0x787882)
            setTxtColor(ui.hpTitle, 0xd4d4dc)
            setTxtColor(ui.hpBadgeLbl, 0xa1a1aa)
            setTxtColor(ui.driversLbl, 0x70707a)
            setTxtColor(ui.s1Val, 0xd4d4dc)
            setTxtColor(ui.s1Sub, 0x585862)
            setTxtColor(ui.s2Val, 0xd4d4dc)
            setTxtColor(ui.s2Sub, 0x585862)
            setTxtColor(ui.s3Val, 0xd4d4dc)
        else
            root:set({ bg_color = 0x000000 })
            ui.secTrack:set({ bg_color = 0x0c3e6e, bg_opa = lvgl.OPA(20) })
            ui.secFill:set({ bg_color = 0x1fc8ff })
            ui.hpBarBg:set({ bg_color = 0x0a385e, bg_opa = lvgl.OPA(22) })
            setTxtColor(ui.batLbl, 0x062542)
            setTxtColor(ui.dateLbl, 0x072848)
            setTxtColor(ui.timeLbl, 0x05223e)
            setTxtColor(ui.secLbl, 0xffffff)
            setTxtColor(ui.hpTitle, 0x05263d)
            setTxtColor(ui.hpBadgeLbl, 0xffffff)
            setTxtColor(ui.driversLbl, 0x0b3452)
            setTxtColor(ui.s1Val, 0x05223d)
            setTxtColor(ui.s1Sub, 0x1f5470)
            setTxtColor(ui.s2Val, 0x05223d)
            setTxtColor(ui.s2Sub, 0x1f5470)
            setTxtColor(ui.s3Val, 0x05281c)
        end
        if ui.s1Ico then
            local i1 = metricView(slots[1])
            local i2 = metricView(slots[2])
            local i3 = metricView(slots[3])
            setSrc(ui.s1Ico, i1)
            setSrc(ui.s2Ico, i2)
            setSrc(ui.s3Ico, i3)
        end
    end

    local function refreshBattery()
        if not ui.batLbl then return end
        local txt = state.battery and (tostring(state.battery) .. "%" .. ((state.charging and state.charging > 0) and "+" or "")) or "--%"
        setTxt(ui.batLbl, txt)
    end

    local function refreshSlots()
        if not ui.s1Ico then return end
        local i1, v1, sub1 = metricView(slots[1])
        setSrc(ui.s1Ico, i1)
        setTxt(ui.s1Val, v1)
        setTxt(ui.s1Sub, sub1)

        local i2, v2, sub2 = metricView(slots[2])
        setSrc(ui.s2Ico, i2)
        setTxt(ui.s2Val, v2)
        setTxt(ui.s2Sub, sub2)

        local i3, _, _, w3 = metricView(slots[3])
        setSrc(ui.s3Ico, i3)
        setTxt(ui.s3Val, w3)
    end

    local function createUI()
        local initNight = shouldBeNight()
        state.isNight = initNight
        local sp = initNight and THEME_SPRITES.night or THEME_SPRITES.day
        local pfx = initNight and "n_" or ""

        ui.bg = mkImage(root, { x = 0, y = 0, src = sp.bg })

        ui.batPill = mkImage(root, { x = 64, y = 18, src = sp.bat })
        ui.batLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 4, y_ofs = 22 },
            text = "--%",
            text_color = initNight and 0x787882 or 0x062542,
            fontSize = 11,
        })

        ui.datePill = mkImage(root, { x = 44, y = 46, src = sp.date })
        ui.dateLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 0, y_ofs = 50 },
            text = "-- • --.--",
            text_color = initNight and 0x787882 or 0x072848,
            fontSize = 12,
        })

        ui.timeCard = mkImage(root, { x = 12, y = 78, src = sp.cardTime })
        ui.timeLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 0, y_ofs = 86 },
            text = "--:--",
            text_color = initNight and 0xffffff or 0x05223e,
            fontSize = 48,
        })

        ui.secTrack = makePassThrough(lvgl.Object(root, {
            x = 24, y = 158, w = 104, h = 12,
            radius = 6,
            bg_color = initNight and 0x16161a or 0x0c3e6e,
            bg_opa = lvgl.OPA(initNight and 100 or 20),
            border_width = 0,
            pad_all = 1,
        }))
        ui.secTrack:clear_flag(lvgl.FLAG.SCROLLABLE)

        ui.secFill = makePassThrough(lvgl.Object(ui.secTrack, {
            x = 0, y = 0, w = 6, h = 10,
            radius = 5,
            bg_color = initNight and 0x6e6e78 or 0x1fc8ff,
            bg_opa = lvgl.OPA(100),
            border_width = 0,
        }))
        ui.secOverlay = mkImage(root, { x = 24, y = 158, src = sp.secOverlay })

        ui.secPill = mkImage(root, { x = 134, y = 150, src = sp.pillSec })
        ui.secLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 55, y_ofs = 155 },
            text = ":--",
            text_color = initNight and 0x787882 or 0xffffff,
            fontSize = 14,
        })

        ui.hpCard = mkImage(root, { x = 12, y = 224, src = sp.cardHp })
        ui.hpOrb = mkImage(root, { x = 83, y = 201, src = sp.orbs[5] })

        ui.hpTitle = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 24, y_ofs = 252 },
            text = "HP --/100",
            text_color = initNight and 0xd4d4dc or 0x05263d,
            fontSize = 18,
        })

        ui.hpBadge = mkImage(root, { x = 130, y = 252, src = sp.badges[5] })
        ui.hpBadgeLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 53, y_ofs = 256 },
            text = "...",
            text_color = initNight and 0xa1a1aa or 0xffffff,
            fontSize = 10,
        })

        ui.hpBarBg = makePassThrough(lvgl.Object(root, {
            x = 24, y = 292, w = 164, h = 22,
            radius = 11,
            bg_color = initNight and 0x121216 or 0x0a385e,
            bg_opa = lvgl.OPA(initNight and 100 or 22),
            border_width = 0,
            pad_all = 2,
        }))
        ui.hpBarBg:clear_flag(lvgl.FLAG.SCROLLABLE)

        ui.hpFill = makePassThrough(lvgl.Object(ui.hpBarBg, {
            x = 0, y = 0, w = 82, h = 18,
            radius = 9,
            bg_color = initNight and 0x8a8a94 or 0xffbe26,
            bg_opa = lvgl.OPA(100),
            border_width = 0,
        }))
        ui.hpBarOverlay = mkImage(root, { x = 24, y = 292, src = sp.hpOverlay })

        ui.driversLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 0, y_ofs = 334 },
            text = "Сон --  •  Утро --",
            text_color = initNight and 0x70707a or 0x0b3452,
            fontSize = 11,
        })

        -- Slot 1 (left 90x42)
        ui.s1Bg = mkImage(root, { x = 12, y = 380, src = sp.pillSmall })
        ui.s1Ico = mkImage(root, { x = 21, y = 389, src = asset(pfx .. "ico_hr.png") })
        ui.s1Val = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 49, y_ofs = 384 },
            text = "--",
            text_color = initNight and 0xd4d4dc or 0x05223d,
            fontSize = 14,
        })
        ui.s1Sub = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 49, y_ofs = 403 },
            text = "уд/мин",
            text_color = initNight and 0x585862 or 0x1f5470,
            fontSize = 9,
        })

        -- Slot 2 (right 90x42)
        ui.s2Bg = mkImage(root, { x = 110, y = 380, src = sp.pillSmall })
        ui.s2Ico = mkImage(root, { x = 119, y = 389, src = asset(pfx .. "ico_spo2.png") })
        ui.s2Val = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 147, y_ofs = 384 },
            text = "--%",
            text_color = initNight and 0xd4d4dc or 0x05223d,
            fontSize = 14,
        })
        ui.s2Sub = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 147, y_ofs = 403 },
            text = "SpO2",
            text_color = initNight and 0x585862 or 0x1f5470,
            fontSize = 9,
        })

        -- Slot 3 (wide 146x40)
        ui.s3Bg = mkImage(root, { x = 33, y = 430, src = sp.pillWide })
        ui.s3Ico = mkImage(root, { x = 44, y = 438, src = asset(pfx .. "ico_steps.png") })
        ui.s3Val = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 74, y_ofs = 441 },
            text = "0 шагов",
            text_color = initNight and 0xd4d4dc or 0x05281c,
            fontSize = 13,
        })
    end

    local function refreshTime()
        if not state.screenOn or not ui.timeLbl then return end
        if state.hour and state.minute then
            applyTheme(false)
            setTxt(ui.timeLbl, string.format("%02d:%02d", state.hour, state.minute))
        end
        if state.second then
            setTxt(ui.secLbl, string.format(":%02d", state.second))
            local sw = math.max(6, math.floor((state.second / 60) * 100 + 0.5))
            setW(ui.secFill, sw)
        end
    end

    local function refreshDate()
        if not state.screenOn or not ui.dateLbl then return end
        if state.day and state.month then
            local widx = ((state.week or 0) % 7) + 1
            local wname = WEEK_RU[widx] or "ВС"
            setTxt(ui.dateLbl, string.format("%s • %02d.%02d", wname, state.day, state.month))
        end
    end

    local function updateHPState(force)
        local ts = nowSec()
        if ts > 0 and state.bootTs == 0 then
            state.bootTs = ts
        end
        local minGap = state.screenOn and HP_RECALC_MIN_GAP_SEC or HP_BG_MIN_GAP_SEC
        if not force and state.lastHpSec >= 0 and ts > 0 and (ts - state.lastHpSec) < minGap then
            return false
        end

        local dt = 0
        if ts > 0 and state.lastSmoothTs > 0 then
            dt = ts - state.lastSmoothTs
            if dt < 0 then dt = 0 end
        end
        state.lastHpSec = ts

        local sleepPct, durMins, sleepTxt = resolveSleep()
        state.sleepTxt = sleepTxt
        local targetHp = computeHP(sleepPct, durMins, ts, dt)
        state.targetHp = targetHp

        local sleepSnapped = false
        if sleepPct ~= nil then
            if not state.hadSleep then
                state.hadSleep = true
                sleepSnapped = true
            elseif state.lastSleepPct ~= nil and math.abs(sleepPct - state.lastSleepPct) >= 10 then
                state.sleepSettleUntil = (ts > 0) and (ts + 8) or 0
                sleepSnapped = true
            end
            state.lastSleepPct = sleepPct
        end

        local inBootWindow = (ts <= 0) or (state.bootTs <= 0) or ((ts - state.bootTs) <= BOOT_SETTLE_SEC)
        local inSleepSettle = (ts > 0 and state.sleepSettleUntil > 0 and ts <= state.sleepSettleUntil)

        if state.hpSmooth == nil or not state.hpSettled or sleepSnapped or inSleepSettle then
            state.hpSmooth = targetHp
            if not inBootWindow then
                state.hpSettled = true
            end
        elseif dt > 0 then
            local delta = (targetHp - state.hpSmooth) * expDecay(dt, HP_TAU_SEC)
            local maxStep = HP_MAX_RATE_PER_SEC * dt
            delta = clamp(delta, -maxStep, maxStep)
            state.hpSmooth = clamp(state.hpSmooth + delta, 0, 100)
        end

        if ts > 0 then
            state.lastSmoothTs = ts
        end
        state.hp = math.floor(clamp(state.hpSmooth, 0, 100) + 0.5)
        return true
    end

    local function refreshHP(force)
        updateHPState(force)
        if not state.screenOn or not ui.hpTitle then return end
        applyTheme(false)

        setTxt(ui.hpTitle, string.format("HP %d/100", state.hp))
        local fw = math.max(10, math.floor((state.hp / 100) * 158 + 0.5))
        setW(ui.hpFill, fw)

        local tier = math.min(9, math.max(0, math.floor(state.hp / 10)))
        if tier ~= lastTier then
            lastTier = tier
            local sp = state.isNight and THEME_SPRITES.night or THEME_SPRITES.day
            local t = HP_TIERS[tier]
            ui.hpFill:set({ bg_color = state.isNight and t.nightBar or t.dayBar })
            setSrc(ui.hpOrb, sp.orbs[tier])
            setSrc(ui.hpBadge, sp.badges[tier])
            setTxt(ui.hpBadgeLbl, t.label)
            setTxtColor(ui.hpBadgeLbl, state.isNight and t.nightTxt or 0xffffff)
        end

        setTxt(ui.driversLbl, string.format("%s  •  Утро %d", state.sleepTxt, state.hpStart or state.hp))
        refreshSlots()
    end

    local function bindSubscriptions()
        if not ok_dm or not dataman then return end
        local function subInt(key, minV, maxV, fn)
            pcall(dataman.subscribe, key, root, function(_, val)
                pcall(fn, decodeInt(val, minV, maxV))
            end)
            if type(dataman.get) == "function" then
                local ok_g, val = pcall(dataman.get, key)
                if ok_g and val ~= nil then pcall(fn, decodeInt(val, minV, maxV)) end
            end
        end
        local function subFixed(key, minV, maxV, fn)
            pcall(dataman.subscribe, key, root, function(_, val)
                pcall(fn, decodeFixed(val, minV, maxV))
            end)
            if type(dataman.get) == "function" then
                local ok_g, val = pcall(dataman.get, key)
                if ok_g and val ~= nil then pcall(fn, decodeFixed(val, minV, maxV)) end
            end
        end

        subInt("timeHour", 0, 23, function(v)
            if v then
                local prev = state.isNight
                state.hour = v
                refreshTime()
                if state.isNight ~= prev then refreshHP(true) end
            end
        end)
        subInt("timeMinute", 0, 59, function(v) if v then state.minute = v; refreshTime(); refreshHP(true) end end)
        subInt("timeSecond", 0, 59, function(v) if v then state.second = v; refreshTime() end end)

        subInt("dateMonth", 1, 12, function(v) if v then state.month = v; refreshDate() end end)
        subInt("dateDay", 1, 31, function(v) if v then state.day = v; refreshDate() end end)
        subInt("dateWeek", 0, 6, function(v) if v then state.week = v; refreshDate() end end)

        subInt("systemStatusBattery", 0, 100, function(v) state.battery = v; if state.screenOn then refreshBattery() end end)
        subInt("systemStatusCharge", 0, 10, function(v) if v ~= nil then state.charging = v; if state.screenOn then refreshBattery() end end end)

        subFixed("healthSleepDuration", 0, 1440, function(v) state.sleepDurH = v; refreshHP(true) end)
        subInt("healthSleepDurationMinute", 0, 59, function(v) state.sleepDurM = v; refreshHP(true) end)
        subInt("healthSleepScore", 1, 100, function(v) state.sleepScore = v; refreshHP(true) end)
        subInt("healthSleepTargetProgress", 1, 100, function(v) state.sleepProgress = v; refreshHP(true) end)
        subInt("healthSleepQuality", 1, 4, function(v) state.sleepQuality = v; refreshHP(true) end)
        subInt("healthSleepHRV", 1, 3, function(v) state.sleepHRV = v; refreshHP(true) end)
        subInt("healthSleepTarget", 1, 24, function(v) if v then state.sleepTarget = v; refreshHP(true) end end)

        subInt("healthStandCount", 0, 24, function(v) if v ~= nil then state.stand = v; refreshHP(true) end end)
        subInt("healthStandProgress", 0, 200, function(v) if v ~= nil then state.standProgress = v; refreshHP(false) end end)
        subInt("healthHeartRate", 25, 240, function(v)
            if v ~= nil then
                state.hr = v
                state.hrTs = nowSec()
                refreshHP(false)
            end
        end)
        subInt("healthHeartRateMin", 25, 200, function(v) if v ~= nil then state.hrMin = v; refreshHP(true) end end)

        -- Official Vela stress key is healthPressureIndex; keep healthStress as passive fallback
        subInt("healthPressureIndex", 1, 100, function(v)
            if v ~= nil then
                state.stress = v
                state.stressTs = nowSec()
                refreshHP(false)
            end
        end)
        subInt("healthStress", 1, 100, function(v)
            if v ~= nil and state.stress == nil then
                state.stress = v
                state.stressTs = nowSec()
                refreshHP(false)
            end
        end)

        subInt("healthCalorie", 0, 10000, function(v) if v ~= nil then state.calories = v; refreshHP(false) end end)
        subInt("healthCalorieProgress", 0, 200, function(v) if v ~= nil then state.calProgress = v; refreshHP(false) end end)
        subInt("healthOxygenSpO2", 50, 100, function(v) if v ~= nil then state.spo2 = v; refreshHP(false) end end)

        subInt("healthStepProgress", 0, 500, function(v) if v ~= nil then state.stepProgress = v; refreshHP(false) end end)
        subInt("healthExerciseDuration", 0, 1440, function(v) if v ~= nil then state.exerciseMin = v; refreshHP(false) end end)
        subInt("healthMiscRecoveryTime", 0, 200, function(v) if v ~= nil then state.recoveryHours = v; refreshHP(true) end end)
        subInt("healthMiscTodayVitalityValue", 0, 500, function(v) if v ~= nil then state.vitalityToday = v; refreshHP(false) end end)
        subInt("healthMiscSevenDaysVitalityValue", 0, 1000, function(v) if v ~= nil then state.vitality7d = v; refreshHP(true) end end)

        subInt("healthStepCount", 0, 500000, function(v)
            if v ~= nil then
                local ts = nowSec()
                if state.prevSteps ~= nil then
                    local delta = v - state.prevSteps
                    if delta > 0 and ts > 0 then
                        state.moveLog[#state.moveLog + 1] = { t = ts, d = delta }
                        if recentStepCount(ts) >= 15 then
                            state.lastMoveTs = ts
                        end
                    elseif delta < 0 then
                        state.moveLog = {}
                    end
                end
                state.prevSteps = v
                state.steps = v
                refreshHP(false)
            end
        end)
    end

    local ok, err = xpcall(function()
        createUI()
        bindSubscriptions()
        applyTheme(true)
        refreshTime()
        refreshDate()
        refreshBattery()
        refreshHP(true)
    end, debug.traceback)

    if not ok then
        lvgl.Label(root, {
            align = { type = TOP_LEFT, x_ofs = 12, y_ofs = 60 },
            w = 188,
            text = "LUA ERR:\n" .. tostring(err),
            text_color = 0xffffff,
        })
    end

    function pageOnResume()
        state.screenOn = true
        if ui.timeLbl then
            pcall(refreshTime)
            pcall(refreshDate)
            pcall(refreshBattery)
            pcall(refreshHP, true)
        end
    end

    function pageOnPause()
        state.screenOn = false
    end

    function ScreenStateChangedCB(pre, now, _)
        if pre ~= "ON" and now == "ON" then
            pageOnResume()
        elseif pre == "ON" and now ~= "ON" then
            pageOnPause()
        end
    end
end

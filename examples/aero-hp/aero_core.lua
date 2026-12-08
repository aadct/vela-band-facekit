-- Aero HP Core Engine for Xiaomi Smart Band 11 (212x520, R=106, VelaOS / LVGL Lua)
-- Continuous smoothstep HP model (zero sudden jumps), verified Vela dataman keys, background render guard

return function(presetSlots)
    local lvgl = require("lvgl")
    local ok_dm, dataman = pcall(require, "dataman")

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

    local MOVE_WINDOW_SEC = 240
    local HP_RECALC_MIN_GAP_SEC = 2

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
        hrMin = nil,
        stress = nil,
        calories = nil,
        calProgress = nil,
        spo2 = nil,
        steps = 0,
        stepProgress = nil,
        exerciseMin = nil,
        recoveryHours = nil,
        vitalityToday = nil,
        prevSteps = nil,
        moveLog = {},
        hp = 20,
        sleepTxt = "Сон --",
        screenOn = true,
        lastHpSec = -1,
    }

    local function nowSec()
        if os and type(os.time) == "function" then
            local ok_t, t = pcall(os.time)
            if ok_t and type(t) == "number" then return t end
        end
        return 0
    end

    local function recentStepCount(ts)
        if ts <= 0 then return 0 end
        while #state.moveLog > 0 and (ts - state.moveLog[1].t) > MOVE_WINDOW_SEC do
            table.remove(state.moveLog, 1)
        end
        local sum = 0
        for _, e in ipairs(state.moveLog) do sum = sum + e.d end
        return sum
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

        local targetH = math.max(8, state.sleepTarget or 0)
        local normTarget = math.max(420, targetH * 60)
        local durPct = durMins and clamp((durMins / normTarget) * 100, 0, 105) or nil
        local scorePct = state.sleepScore

        local effPct = nil
        if durPct and scorePct then
            effPct = math.min(durPct, durPct * 0.55 + scorePct * 0.45)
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
        return effPct, txt
    end

    local function computeHP(sleepPct)
        -- 1) Nonlinear sleep curve: 5 + 75 * r^1.85 (continuous per-minute curve)
        local base
        if sleepPct ~= nil then
            local r = clamp(sleepPct / 100, 0, 1.05)
            base = 5 + 75 * (r ^ 1.85)
        else
            base = 40
        end

        -- 2) Smooth activity + standing bonus (max +16) using user goals when available
        local stepRatio = state.stepProgress and (state.stepProgress / 100) or (state.steps / 8000)
        local calRatio = state.calProgress and (state.calProgress / 100) or (state.calories and (state.calories / 350) or 0)
        local exRatio = state.exerciseMin and (state.exerciseMin / 30) or 0
        local actDrive = math.max(stepRatio, calRatio, exRatio * 0.85, 0)
        local activityBonus = 11 * (1 - (2.718281828 ^ (-1.4 * actDrive)))
        local standRatio = state.standProgress or clamp((state.stand / 12) * 100, 0, 100)
        local standBonus = 5 * smoothstep(standRatio, 0, 100)
        local vitBonus = state.vitalityToday and (2.5 * smoothstep(state.vitalityToday, 0, 15)) or 0

        -- 3) Smooth daytime sedentary penalty (gradual 11:00 -> 16:00, fades smoothly across 0..4.5 stands)
        local idlePenalty = 0
        if state.hour then
            local dayHours = state.hour + (state.minute or 0) / 60
            local timeFactor = smoothstep(dayHours, 11.0, 16.0)
            local standDeficit = 1 - smoothstep(state.stand, 0, 4.5)
            idlePenalty = 8 * timeFactor * standDeficit
        end

        -- 4) Smooth rest/motion transition across 20..80 steps in 4 min (no 59->60 step cliff)
        local recent4m = recentStepCount(nowSec())
        local restWeight = 1 - smoothstep(recent4m, 20, 80)
        local hrRestPen = 0
        local hrLoadPen = 0
        if state.hr then
            if state.hr > 66 then
                hrRestPen = math.min(26, (state.hr - 66) * 0.65) * restWeight
            end
            if state.hr > 155 then
                hrLoadPen = math.min(16, (state.hr - 155) * 0.45) * (1 - restWeight)
            end
        end

        -- 5) Continuous curves for min resting HR, stress index, SpO2, recovery time
        local minHrPen = state.hrMin and (12 * smoothstep(state.hrMin, 58, 82)) or 0
        local stressPen = state.stress and (18 * smoothstep(state.stress, 38, 95)) or 0
        local spo2Pen = state.spo2 and (20 * (1 - smoothstep(state.spo2, 89, 96))) or 0
        local recoveryPen = state.recoveryHours and (12 * smoothstep(state.recoveryHours, 0, 36)) or 0

        local hrvAdj = 0
        if state.sleepHRV == 1 then
            hrvAdj = -8
        elseif state.sleepHRV == 3 then
            hrvAdj = 3
        end
        local qualPenalty = (state.sleepQuality == 1) and 5 or 0

        local raw = base + activityBonus + standBonus + vitBonus + hrvAdj
            - idlePenalty - hrRestPen - hrLoadPen - minHrPen - stressPen - spo2Pen - recoveryPen - qualPenalty
        return math.floor(clamp(raw, 0, 100) + 0.5)
    end

    local function metricView(id)
        if id == "hr" then
            local v = state.hr and tostring(state.hr) or "--"
            return asset("ico_hr.png"), v, "уд/мин", (state.hr and (v .. " уд/мин") or "-- уд/мин")
        elseif id == "spo2" then
            local v = state.spo2 and (tostring(state.spo2) .. "%") or "--%"
            return asset("ico_spo2.png"), v, "SpO2", ("SpO2: " .. v)
        elseif id == "steps" then
            local sv = (state.steps >= 10000) and string.format("%.1fk", state.steps / 1000) or tostring(state.steps)
            return asset("ico_steps.png"), sv, "шагов", (formatSteps(state.steps) .. " шагов")
        elseif id == "calories" then
            local cv = state.calories and tostring(state.calories) or (state.calProgress and (tostring(state.calProgress) .. "%") or "--")
            return asset("ico_cal.png"), cv, "ккал", (state.calories and (tostring(state.calories) .. " ккал") or "-- ккал")
        else -- stress
            local stv = state.stress and tostring(state.stress) or "--"
            return asset("ico_stress.png"), stv, "стресс", ("Стресс: " .. stv)
        end
    end

    local root = lvgl.Object(nil, {
        w = SW,
        h = SH,
        bg_color = 0x07438d,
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
    local cacheText, cacheSrc, cacheW = {}, {}, {}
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

    local ui = {}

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
        ui.bg = mkImage(root, { x = 0, y = 0, src = asset("bg_212x520.png") })

        ui.batPill = mkImage(root, { x = 64, y = 18, src = asset("pill_bat.png") })
        ui.batLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 4, y_ofs = 22 },
            text = "--%",
            text_color = 0x062542,
            fontSize = 11,
        })

        ui.datePill = mkImage(root, { x = 44, y = 46, src = asset("pill_date.png") })
        ui.dateLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 0, y_ofs = 50 },
            text = "-- • --.--",
            text_color = 0x072848,
            fontSize = 12,
        })

        ui.timeCard = mkImage(root, { x = 12, y = 78, src = asset("card_time.png") })
        ui.timeLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 0, y_ofs = 86 },
            text = "--:--",
            text_color = 0x05223e,
            fontSize = 48,
        })

        ui.secTrack = makePassThrough(lvgl.Object(root, {
            x = 24, y = 158, w = 104, h = 12,
            radius = 6,
            bg_color = 0x0c3e6e,
            bg_opa = lvgl.OPA(20),
            border_width = 0,
            pad_all = 1,
        }))
        ui.secTrack:clear_flag(lvgl.FLAG.SCROLLABLE)

        ui.secFill = makePassThrough(lvgl.Object(ui.secTrack, {
            x = 0, y = 0, w = 6, h = 10,
            radius = 5,
            bg_color = 0x1fc8ff,
            bg_opa = lvgl.OPA(100),
            border_width = 0,
        }))
        ui.secOverlay = mkImage(root, { x = 24, y = 158, src = asset("sec_bar_overlay.png") })

        ui.secPill = mkImage(root, { x = 134, y = 150, src = asset("pill_sec.png") })
        ui.secLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 55, y_ofs = 155 },
            text = ":--",
            text_color = 0xffffff,
            fontSize = 14,
        })

        ui.hpCard = mkImage(root, { x = 12, y = 224, src = asset("card_hp.png") })
        ui.hpOrb = mkImage(root, { x = 83, y = 201, src = asset("orb_hp_amber.png") })

        ui.hpTitle = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 24, y_ofs = 252 },
            text = "HP --/100",
            text_color = 0x05263d,
            fontSize = 18,
        })

        ui.hpBadge = mkImage(root, { x = 130, y = 252, src = asset("badge_warn.png") })
        ui.hpBadgeLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 53, y_ofs = 256 },
            text = "...",
            text_color = 0xffffff,
            fontSize = 10,
        })

        ui.hpBarBg = makePassThrough(lvgl.Object(root, {
            x = 24, y = 292, w = 164, h = 22,
            radius = 11,
            bg_color = 0x0a385e,
            bg_opa = lvgl.OPA(22),
            border_width = 0,
            pad_all = 2,
        }))
        ui.hpBarBg:clear_flag(lvgl.FLAG.SCROLLABLE)

        ui.hpFill = makePassThrough(lvgl.Object(ui.hpBarBg, {
            x = 0, y = 0, w = 82, h = 18,
            radius = 9,
            bg_color = 0xffbe26,
            bg_opa = lvgl.OPA(100),
            border_width = 0,
        }))
        ui.hpBarOverlay = mkImage(root, { x = 24, y = 292, src = asset("hp_bar_overlay.png") })

        ui.driversLbl = mkLabel(root, {
            align = { type = TOP_MID, x_ofs = 0, y_ofs = 334 },
            text = "Сон --  •  Встав 0/12",
            text_color = 0x0b3452,
            fontSize = 11,
        })

        -- Slot 1 (left 90x42)
        ui.s1Bg = mkImage(root, { x = 12, y = 380, src = asset("pill_small.png") })
        ui.s1Ico = mkImage(root, { x = 21, y = 389, src = asset("ico_hr.png") })
        ui.s1Val = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 49, y_ofs = 384 },
            text = "--",
            text_color = 0x05223d,
            fontSize = 14,
        })
        ui.s1Sub = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 49, y_ofs = 403 },
            text = "уд/мин",
            text_color = 0x1f5470,
            fontSize = 9,
        })

        -- Slot 2 (right 90x42)
        ui.s2Bg = mkImage(root, { x = 110, y = 380, src = asset("pill_small.png") })
        ui.s2Ico = mkImage(root, { x = 119, y = 389, src = asset("ico_spo2.png") })
        ui.s2Val = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 147, y_ofs = 384 },
            text = "--%",
            text_color = 0x05223d,
            fontSize = 14,
        })
        ui.s2Sub = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 147, y_ofs = 403 },
            text = "SpO2",
            text_color = 0x1f5470,
            fontSize = 9,
        })

        -- Slot 3 (wide 146x40)
        ui.s3Bg = mkImage(root, { x = 33, y = 430, src = asset("pill_wide.png") })
        ui.s3Ico = mkImage(root, { x = 44, y = 438, src = asset("ico_steps.png") })
        ui.s3Val = mkLabel(root, {
            align = { type = TOP_LEFT, x_ofs = 74, y_ofs = 441 },
            text = "0 шагов",
            text_color = 0x05281c,
            fontSize = 13,
        })
    end

    local function refreshTime()
        if not state.screenOn or not ui.timeLbl then return end
        if state.hour and state.minute then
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

    local lastTier = ""
    local function refreshHP(force)
        if not state.screenOn or not ui.hpTitle then return end
        local ts = nowSec()
        if force or state.lastHpSec < 0 or ts <= 0 or (ts - state.lastHpSec) >= HP_RECALC_MIN_GAP_SEC then
            state.lastHpSec = ts
            local sleepPct, sleepTxt = resolveSleep()
            state.sleepTxt = sleepTxt
            state.hp = computeHP(sleepPct)

            setTxt(ui.hpTitle, string.format("HP %d/100", state.hp))
            local fw = math.max(10, math.floor((state.hp / 100) * 158 + 0.5))
            setW(ui.hpFill, fw)

            local tier = (state.hp < 30) and "crit" or ((state.hp < 65) and "warn" or "ok")
            if tier ~= lastTier then
                lastTier = tier
                if tier == "crit" then
                    ui.hpFill:set({ bg_color = 0xff3d5a })
                    setSrc(ui.hpOrb, asset("orb_hp_red.png"))
                    setSrc(ui.hpBadge, asset("badge_crit.png"))
                    setTxt(ui.hpBadgeLbl, "НИЗКИЙ")
                elseif tier == "warn" then
                    ui.hpFill:set({ bg_color = 0xffbe26 })
                    setSrc(ui.hpOrb, asset("orb_hp_amber.png"))
                    setSrc(ui.hpBadge, asset("badge_warn.png"))
                    setTxt(ui.hpBadgeLbl, "УСТАЛ")
                else
                    ui.hpFill:set({ bg_color = 0x37e26e })
                    setSrc(ui.hpOrb, asset("orb_hp_green.png"))
                    setSrc(ui.hpBadge, asset("badge_ok.png"))
                    setTxt(ui.hpBadgeLbl, "БОДР")
                end
            end

            setTxt(ui.driversLbl, string.format("%s  •  Встав %d/12", sleepTxt, state.stand))
        end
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

        subInt("timeHour", 0, 23, function(v) if v then state.hour = v; refreshTime() end end)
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

        subInt("healthStandCount", 0, 24, function(v) if v then state.stand = v; refreshHP(true) end end)
        subInt("healthStandProgress", 0, 200, function(v) state.standProgress = v; refreshHP(false) end)
        subInt("healthHeartRate", 25, 240, function(v) state.hr = v; refreshHP(false) end)
        subInt("healthHeartRateMin", 25, 200, function(v) state.hrMin = v; refreshHP(true) end)

        -- Official Vela stress key is healthPressureIndex; keep healthStress as passive fallback
        subInt("healthPressureIndex", 1, 100, function(v) state.stress = v; refreshHP(false) end)
        subInt("healthStress", 1, 100, function(v) if v and not state.stress then state.stress = v; refreshHP(false) end end)

        subInt("healthCalorie", 0, 10000, function(v) state.calories = v; refreshHP(false) end)
        subInt("healthCalorieProgress", 0, 200, function(v) state.calProgress = v; refreshHP(false) end)
        subInt("healthOxygenSpO2", 50, 100, function(v) state.spo2 = v; refreshHP(false) end)

        subInt("healthStepProgress", 0, 500, function(v) state.stepProgress = v; refreshHP(false) end)
        subInt("healthExerciseDuration", 0, 1440, function(v) state.exerciseMin = v; refreshHP(false) end)
        subInt("healthMiscRecoveryTime", 0, 200, function(v) state.recoveryHours = v; refreshHP(true) end)
        subInt("healthMiscTodayVitalityValue", 0, 500, function(v) state.vitalityToday = v; refreshHP(false) end)

        subInt("healthStepCount", 0, 500000, function(v)
            if v then
                local ts = nowSec()
                if state.prevSteps ~= nil then
                    local delta = v - state.prevSteps
                    if delta > 0 and ts > 0 then
                        state.moveLog[#state.moveLog + 1] = { t = ts, d = delta }
                        recentStepCount(ts)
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

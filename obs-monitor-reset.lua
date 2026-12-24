-- obs-monitor-reset.lua
-- Автоматический сброс буфера аудиомониторинга OBS.
--
-- OBS не подстраивает буфер мониторинга для источников без видео. Из-за
-- расхождения часов микрофона и устройства вывода буфер постепенно растёт,
-- и звук в наушниках / виртуальном кабеле начинает отставать. Периодическое
-- выключение и включение мониторинга пересоздаёт аудиомонитор и очищает буфер.
-- На запись и стрим это не влияет.
--
-- Обсуждение бага: https://github.com/obsproject/obs-studio/issues/4531
--
-- Установка:
--   1. Tools -> Scripts -> "+" -> выбрать этот файл.
--   2. Выбрать источник: Mic/Aux или имя микрофона (например, "Fifine AM8").
--   3. Оставить интервал 600 сек (10 мин) или уменьшить до 300 сек.
--   4. Нажать "Сбросить сейчас" для проверки.

local obs = obslua

local MT_NONE = obs.OBS_MONITORING_TYPE_NONE or 0
local AUDIO_FLAG = obs.OBS_SOURCE_AUDIO or 2

local source_name = ""
local interval_sec = 600
local warned_missing = false

local function timestamp()
    return os.date("%H:%M:%S")
end

local function log_info(msg)
    obs.script_log(obs.LOG_INFO, "[" .. timestamp() .. "] [monitor-reset] " .. msg)
end

local function log_warn(msg)
    obs.script_log(obs.LOG_WARNING, "[" .. timestamp() .. "] [monitor-reset] " .. msg)
end

local function has_audio(src)
    local flags = obs.obs_source_get_output_flags(src)
    return math.floor(flags / AUDIO_FLAG) % 2 == 1
end

-- Глобальные устройства (Mic/Aux, Desktop Audio) не всегда находятся
-- через obs_get_source_by_name, поэтому проверяем ещё и каналы вывода.
local function find_global_source(name)
    -- Каналы 1-6: Desktop Audio 1/2 и Mic/Aux 1-4. Канал 0 — это сцена.
    for ch = 1, 6 do
        local src = obs.obs_get_output_source(ch)
        if src then
            if obs.obs_source_get_name(src) == name then
                return src
            end
            obs.obs_source_release(src)
        end
    end
    return nil
end

local function find_source(name)
    if not name or name == "" then
        return nil
    end

    local src = obs.obs_get_source_by_name(name)
    if src then
        return src
    end

    return find_global_source(name)
end

local function monitoring_is_on(src)
    if obs.obs_source_get_monitoring_enabled then
        return obs.obs_source_get_monitoring_enabled(src)
    end
    return obs.obs_source_get_monitoring_type(src) ~= MT_NONE
end

-- Выключение и включение идут подряд в одном вызове: OBS уничтожает и
-- заново создаёт аудиомонитор синхронно, паузы между ними не нужно.
local function monitoring_cycle(src)
    if obs.obs_source_set_monitoring_enabled then
        obs.obs_source_set_monitoring_enabled(src, false)
        obs.obs_source_set_monitoring_enabled(src, true)
    else
        local t = obs.obs_source_get_monitoring_type(src)
        obs.obs_source_set_monitoring_type(src, MT_NONE)
        obs.obs_source_set_monitoring_type(src, t)
    end
end

local function reset_now()
    local src = find_source(source_name)
    if not src then
        if not warned_missing then
            log_warn("Источник '" .. source_name .. "' не найден. Проверьте имя в настройках скрипта.")
            warned_missing = true
        end
        return
    end
    warned_missing = false

    if monitoring_is_on(src) then
        log_info("Сброс мониторинга: " .. source_name)
        monitoring_cycle(src)
    end
    obs.obs_source_release(src)
end

function script_description()
    return "Периодически перезапускает аудиомониторинг выбранного источника, " ..
           "чтобы звук не отставал со временем.\n\n" ..
           "Во время сброса мониторинг прерывается на долю секунды. " ..
           "На запись и стрим это не влияет.\n\n" ..
           "Workaround для https://github.com/obsproject/obs-studio/issues/4531"
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "source_name", "Mic/Aux")
    obs.obs_data_set_default_int(settings, "interval_sec", 600)
end

function script_properties()
    local props = obs.obs_properties_create()

    local list = obs.obs_properties_add_list(
        props, "source_name", "Источник звука",
        obs.OBS_COMBO_TYPE_EDITABLE, obs.OBS_COMBO_FORMAT_STRING)

    local seen = {}

    local sources = obs.obs_enum_sources()
    if sources then
        for _, src in ipairs(sources) do
            if has_audio(src) then
                local name = obs.obs_source_get_name(src)
                if name and name ~= "" and not seen[name] then
                    seen[name] = true
                    obs.obs_property_list_add_string(list, name, name)
                end
            end
        end
        obs.source_list_release(sources)
    end

    for ch = 1, 6 do
        local src = obs.obs_get_output_source(ch)
        if src then
            local name = obs.obs_source_get_name(src)
            if name and name ~= "" and not seen[name] then
                seen[name] = true
                obs.obs_property_list_add_string(list, name, name)
            end
            obs.obs_source_release(src)
        end
    end

    obs.obs_properties_add_int(props, "interval_sec", "Интервал сброса (сек)", 30, 7200, 30)
    obs.obs_properties_add_button(props, "reset_now", "Сбросить сейчас", function()
        reset_now()
        return false
    end)

    return props
end

function script_update(settings)
    source_name = obs.obs_data_get_string(settings, "source_name") or ""
    interval_sec = obs.obs_data_get_int(settings, "interval_sec")

    if interval_sec < 30 then interval_sec = 30 end

    obs.timer_remove(reset_now)
    if source_name ~= "" then
        obs.timer_add(reset_now, interval_sec * 1000)
        log_info(string.format("Источник '%s', интервал %d сек.",
            source_name, interval_sec))
    else
        log_warn("Источник не выбран, авто-сброс выключен.")
    end
end

function script_load(settings)
    script_update(settings)
end

function script_unload()
    obs.timer_remove(reset_now)
end

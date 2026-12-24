-- obs-short-replay.lua
-- Сохраняет последние 30 секунд отдельной клавишей (по умолчанию Alt+F11).
--
-- Рядом с обычным буфером повтора работает второй, короткий. Он берёт уже
-- закодированное видео и звук у основного, поэтому видеокарту не нагружает.
-- Включается и выключается вместе с основным буфером. Папку и имя файла
-- тоже берёт у него, добавляя "(30 сек)".

local obs = obslua
local ffi = require("ffi")

ffi.cdef[[
void *OpenEventA(unsigned long access, int inherit, const char *name);
int SetEvent(void *event);
int CloseHandle(void *handle);
]]
local kernel32 = ffi.load("kernel32")

local SECONDS = 30
-- Буфер режется по ключевым кадрам (раз в ~4 секунды), поэтому берём с
-- запасом: клип выходит от 30 до 34 секунд, но не короче 30.
local BUFFER_SECONDS = SECONDS + 4

local short = nil          -- короткий буфер
local last_path = nil
local polls = 0
local hotkey_id = obs.OBS_INVALID_HOTKEY_ID

local function log(msg)
    obs.script_log(obs.LOG_INFO, "[short-replay] " .. msg)
end

-- Уведомление ReplayToast.exe, в том же виде, что и obs-replay-toast.lua.
local function toast(path)
    local file = io.open(os.getenv("TEMP") .. "\\obs-replay-toast.txt", "w")
    if not file then return end
    file:write(os.time() .. ".short|SAVED|" .. path)
    file:close()
    local event = kernel32.OpenEventA(0x0002, 0, "Local\\ReplayToastEvent")
    if event ~= nil then
        kernel32.SetEvent(event)
        kernel32.CloseHandle(event)
    end
end

local function start()
    if short then return end
    local main = obs.obs_frontend_get_replay_buffer_output()
    if main == nil then return end
    if obs.obs_output_active(main) then
        local main_settings = obs.obs_output_get_settings(main)
        local settings = obs.obs_data_create()
        obs.obs_data_apply(settings, main_settings)
        obs.obs_data_set_int(settings, "max_time_sec", BUFFER_SECONDS)
        short = obs.obs_output_create("replay_buffer", "Короткий повтор", settings, nil)
        obs.obs_data_release(settings)
        obs.obs_data_release(main_settings)

        obs.obs_output_set_video_encoder(short, obs.obs_output_get_video_encoder(main))
        for i = 0, 5 do
            local encoder = obs.obs_output_get_audio_encoder(main, i)
            if encoder == nil then break end
            obs.obs_output_set_audio_encoder(short, encoder, i)
        end
        if obs.obs_output_start(short) then
            log("Короткий буфер включён")
        else
            log("Не удалось включить короткий буфер: " .. (obs.obs_output_get_last_error(short) or "?"))
            obs.obs_output_release(short)
            short = nil
        end
    end
    obs.obs_output_release(main)
end

local function last_saved()
    local cd = obs.calldata_create()
    obs.proc_handler_call(obs.obs_output_get_proc_handler(short), "get_last_replay", cd)
    local path = obs.calldata_string(cd, "path")
    obs.calldata_destroy(cd)
    return path
end

-- Пока файл пишется, OBS путь не отдаёт. Ждём его здесь, а не по сигналу
-- "saved": сигнал приходит из потока записи и мог бы заблокировать stop().
-- Второй клип за ту же минуту получает то же имя, тогда просто ждём 2 секунды.
local function wait_saved()
    local path = short and last_saved()
    polls = polls + 1
    if short and (not path or path == last_path and polls < 8) then return end
    obs.timer_remove(wait_saved)
    if path then
        last_path = path
        toast(path)
    end
end

local function stop()
    if not short then return end
    obs.timer_remove(wait_saved)
    obs.obs_output_force_stop(short)
    obs.obs_output_release(short)
    short = nil
    last_path = nil
    log("Короткий буфер выключен")
end

local function save(pressed)
    if not pressed then return end
    if not short then
        log("Буфер повтора не запущен, сохранять нечего")
        return
    end
    local main = obs.obs_frontend_get_replay_buffer_output()
    if main == nil then return end
    local main_settings = obs.obs_output_get_settings(main)
    local settings = obs.obs_data_create()
    obs.obs_data_set_string(settings, "directory", obs.obs_data_get_string(main_settings, "directory"))
    obs.obs_data_set_string(settings, "format",
        obs.obs_data_get_string(main_settings, "format") .. " (" .. SECONDS .. " сек)")
    obs.obs_output_update(short, settings)
    obs.obs_data_release(settings)
    obs.obs_data_release(main_settings)
    obs.obs_output_release(main)

    obs.proc_handler_call(obs.obs_output_get_proc_handler(short), "save", nil)
    polls = 0
    obs.timer_remove(wait_saved)
    obs.timer_add(wait_saved, 250)
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED then
        start()
    elseif event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPING
        or event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STOPPED
        or event == obs.OBS_FRONTEND_EVENT_EXIT then
        stop()
    end
end

function script_description()
    return "Сохраняет последние " .. SECONDS .. " секунд отдельной клавишей. " ..
           "Работает, пока включён буфер повтора.\n\n" ..
           "Клавиша: Настройки → Горячие клавиши → «Сохранить последние " .. SECONDS .. " секунд»."
end

function script_load(settings)
    hotkey_id = obs.obs_hotkey_register_frontend("short_replay_save",
        "Сохранить последние " .. SECONDS .. " секунд", save)
    local keys = obs.obs_data_get_array(settings, "hotkey")
    if keys == nil then -- первый запуск
        local default = obs.obs_data_create_from_json('{"hotkey":[{"alt":true,"key":"OBS_KEY_F11"}]}')
        keys = obs.obs_data_get_array(default, "hotkey")
        obs.obs_data_release(default)
    end
    obs.obs_hotkey_load(hotkey_id, keys)
    obs.obs_data_array_release(keys)

    obs.obs_frontend_add_event_callback(on_event)
    start()
end

function script_save(settings)
    local keys = obs.obs_hotkey_save(hotkey_id)
    obs.obs_data_set_array(settings, "hotkey", keys)
    obs.obs_data_array_release(keys)
end

function script_unload()
    obs.obs_frontend_remove_event_callback(on_event)
    stop()
end

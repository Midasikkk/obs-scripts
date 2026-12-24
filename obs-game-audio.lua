-- obs-game-audio.lua
-- Направляет источник "Захват звука приложения" на запущенную игру.
--
-- Раз в секунду скрипт смотрит на активное окно. Если это игра, источник
-- переключается на неё и остаётся на ней, пока игра не закроется (Alt+Tab
-- звук не прерывает). Дорожка выбирается в OBS: Расширенные свойства аудио.
--
-- Что считается игрой:
--   1. exe есть в списке игр Windows (HKCU\System\GameConfigStore);
--   2. exe лежит в папке с играми (steamapps\common, Games, XboxGames...);
--   3. окно создано игровым движком (Unity, Unreal, Source, LWJGL...);
--   4. рядом с exe лежат игровые файлы (steam_api64.dll, UnityPlayer.dll...);
--   5. ничего из этого, но окно 3 секунды занимает весь экран без рамки.
-- Ошибки определения правятся списками в настройках скрипта.
--
-- Повторы и записи складываются по играм: <папка записи>\<Игра>\, без игры -
-- в <папка записи>\Desktop\. Повторы за одну минуту перезаписывают друг друга,
-- так задумано.

local obs = obslua
local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef struct { long left, top, right, bottom; } RECT;
typedef struct { unsigned long cbSize; RECT rcMonitor; RECT rcWork; unsigned long dwFlags; } MONITORINFO;
void *GetForegroundWindow(void);
void *GetTopWindow(void *hwnd);
void *GetWindow(void *hwnd, unsigned int cmd);
int IsWindow(void *hwnd);
int IsWindowVisible(void *hwnd);
int GetWindowRect(void *hwnd, RECT *rect);
long GetWindowLongW(void *hwnd, int index);
unsigned long GetWindowThreadProcessId(void *hwnd, unsigned long *pid);
int GetClassNameW(void *hwnd, wchar_t *buf, int len);
int GetWindowTextW(void *hwnd, wchar_t *buf, int len);
void *MonitorFromWindow(void *hwnd, unsigned long flags);
int GetMonitorInfoW(void *monitor, MONITORINFO *info);
unsigned long CharLowerBuffW(wchar_t *buf, unsigned long len);
unsigned long GetCurrentProcessId(void);
void *OpenProcess(unsigned long access, int inherit, unsigned long pid);
int GetExitCodeProcess(void *process, unsigned long *code);
int QueryFullProcessImageNameW(void *process, unsigned long flags, wchar_t *buf, unsigned long *len);
int CloseHandle(void *handle);
unsigned long GetFileAttributesW(const wchar_t *path);
int WideCharToMultiByte(unsigned int cp, unsigned long flags, const wchar_t *src, int srclen,
                        char *dst, int dstlen, const char *def, int *used);
int MultiByteToWideChar(unsigned int cp, unsigned long flags, const char *src, int srclen,
                        wchar_t *dst, int dstlen);
long RegOpenKeyExA(void *key, const char *sub, unsigned long opt, unsigned long access, void **out);
long RegCloseKey(void *key);
long RegQueryInfoKeyW(void *key, void *cls, void *clslen, void *res, unsigned long *subkeys,
                      void *a, void *b, void *c, void *d, void *e, void *f, uint64_t *lastwrite);
long RegEnumKeyExW(void *key, unsigned long index, wchar_t *name, unsigned long *namelen,
                   void *res, void *cls, void *clslen, void *lastwrite);
long RegGetValueW(void *key, const wchar_t *sub, const wchar_t *value, unsigned long flags,
                  void *type, void *data, unsigned long *size);
]]

local user32 = ffi.load("user32")
local kernel32 = ffi.load("kernel32")
local advapi32 = ffi.load("advapi32")

local CHECK_MS = 1000
local FULLSCREEN_TICKS = 3
local PRIORITY_EXE = 2 -- "сначала по заголовку, иначе окно того же exe"

-- Папки, в которых лежат игры.
local GAME_DIRS = {
    "\\steamapps\\common\\", "\\games\\", "\\xboxgames\\", "\\epic games\\", "\\riot games\\",
    "\\ea games\\", "\\origin games\\", "\\roblox\\versions\\",
}

-- Программы, которые Steam ставит рядом с играми.
local NOT_GAME_DIRS = {
    "\\steamapps\\common\\obs studio\\", "\\steamapps\\common\\wallpaper_engine\\",
    "\\steamapps\\common\\soundpad\\", "\\steamapps\\common\\lossless scaling\\",
    "\\steamapps\\common\\steamvr\\", "\\steamapps\\common\\steamworks shared\\",
}

-- Классы окон игровых движков.
local GAME_CLASSES = {
    ["unitywndclass"] = true, ["unrealwindow"] = true, ["launchunrealuwindowsclient"] = true,
    ["valve001"] = true, ["sdl_app"] = true, ["lwjgl"] = true, ["glfw30"] = true,
    ["grcwindow"] = true, ["yygamemakeryy"] = true, ["engine"] = true, -- engine = Godot
}

-- Файлы, по которым видно, что рядом игра.
local GAME_FILES = { "steam_api64.dll", "steam_api.dll", "unityplayer.dll", "data.win" }

-- Лаунчеры, установщики и т.п.: часть имени exe.
local NOT_GAME_WORDS = { "launcher", "setup", "unins", "crash", "webhelper" }

-- Программы, которые бывают на весь экран или используют игровые движки.
local NOT_GAME_EXES = {}
for exe in ([[
    chrome firefox msedge opera brave vivaldi browser msedgewebview2
    discord telegram 64gram whatsapp whatsapp.root spotify claude code devenv
    steam riotclientux riotclientservices robloxstudiobeta
    vlc mpv mpc-hc64 mpc-be64 potplayermini64 wmplayer microsoft.media.player photos
    snippingtool sharex lightshot starry-seam replaytoast virtualdesktop.streamer
    windowmanager windhawk msiafterburner rtss anydesk
    soffice.bin powerpnt cheatengine-x86_64 cheatengine-x86_64-sse4-avx2
]]):gmatch("%S+") do
    NOT_GAME_EXES[exe .. ".exe"] = true
end

local source_name = ""
local always_game = {}
local never_game = {}

local registry_games = {}
local registry_stamp = nil
local registry_reloads = 0
local verdicts = {}

local target = nil    -- игра, на которую сейчас направлен источник
local applied = nil   -- строка окна, уже записанная в источник
local fullscreen_pid, fullscreen_count = 0, 0
local source_misses = 0

local wbuf = ffi.new("wchar_t[?]", 2048)
local cbuf = ffi.new("char[?]", 8192)

local function log(msg)
    obs.script_log(obs.LOG_INFO, "[game-audio] " .. msg)
end

local function to_utf8(buf, len)
    if len <= 0 then return "" end
    local n = kernel32.WideCharToMultiByte(65001, 0, buf, len, cbuf, 8192, nil, nil)
    return ffi.string(cbuf, n)
end

local function to_wide(str)
    local buf = ffi.new("wchar_t[?]", #str + 1)
    kernel32.MultiByteToWideChar(65001, 0, str, #str, buf, #str)
    return buf
end

-- ---------------------------------------------------------------- Процессы

local function open_process(pid)
    local h = kernel32.OpenProcess(0x1000, 0, pid) -- PROCESS_QUERY_LIMITED_INFORMATION
    if h == nil then return nil end
    return h
end

local function process_path(pid)
    local h = open_process(pid)
    if not h then return nil end
    local len = ffi.new("unsigned long[1]", 2048)
    local ok = kernel32.QueryFullProcessImageNameW(h, 0, wbuf, len)
    kernel32.CloseHandle(h)
    if ok == 0 then return nil end
    local path = to_utf8(wbuf, len[0])
    user32.CharLowerBuffW(wbuf, len[0])
    return path, to_utf8(wbuf, len[0])
end

local function process_alive(pid)
    local h = open_process(pid)
    if not h then return false end
    local code = ffi.new("unsigned long[1]")
    kernel32.GetExitCodeProcess(h, code)
    kernel32.CloseHandle(h)
    return code[0] == 259 -- STILL_ACTIVE
end

-- --------------------------------------------------- Список игр от Windows

local HKCU = ffi.cast("void *", ffi.cast("intptr_t", -0x7FFFFFFF)) -- HKEY_CURRENT_USER

local function read_registry(key, count)
    local games = {}
    local value = to_wide("MatchedExeFullPath")
    local name = ffi.new("wchar_t[256]")
    local len = ffi.new("unsigned long[1]")
    for i = 0, count - 1 do
        len[0] = 256
        if advapi32.RegEnumKeyExW(key, i, name, len, nil, nil, nil, nil) == 0 then
            len[0] = 4096
            if advapi32.RegGetValueW(key, name, value, 2, nil, wbuf, len) == 0 then -- RRF_RT_REG_SZ
                local chars = len[0] / 2 - 1
                user32.CharLowerBuffW(wbuf, chars)
                games[to_utf8(wbuf, chars)] = true
            end
        end
    end
    return games
end

-- Список перечитывается, только когда Windows его изменила. Второй раз - на
-- следующей проверке: путь к exe пишется чуть позже, чем создаётся запись.
local function refresh_registry()
    local out = ffi.new("void *[1]")
    if advapi32.RegOpenKeyExA(HKCU, "System\\GameConfigStore\\Children", 0, 0x20019, out) ~= 0 then
        return
    end
    local count = ffi.new("unsigned long[1]")
    local stamp = ffi.new("uint64_t[1]")
    advapi32.RegQueryInfoKeyW(out[0], nil, nil, nil, count, nil, nil, nil, nil, nil, nil, stamp)
    if registry_stamp ~= stamp[0] then
        registry_stamp = stamp[0]
        registry_reloads = 2
    end
    if registry_reloads > 0 then
        registry_reloads = registry_reloads - 1
        registry_games = read_registry(out[0], count[0])
        verdicts = {}
    end
    advapi32.RegCloseKey(out[0])
end

-- ------------------------------------------------------------- Определение

local function contains_any(str, list)
    for _, part in ipairs(list) do
        if str:find(part, 1, true) then return true end
    end
    return false
end

local function not_game(win)
    if never_game[win.exe] then return true end
    if always_game[win.exe] then return false end
    return NOT_GAME_EXES[win.exe] or win.path:find("^%a:\\windows\\") ~= nil
        or contains_any(win.exe, NOT_GAME_WORDS) or contains_any(win.path, NOT_GAME_DIRS)
end

local function has_game_files(win)
    local dir = win.path:match("^(.*\\)")
    for _, file in ipairs(GAME_FILES) do
        if kernel32.GetFileAttributesW(to_wide(dir .. file)) ~= 0xFFFFFFFF then return true end
    end
    return false
end

local function is_game(win)
    local key = win.path .. "|" .. win.class
    if verdicts[key] == nil then
        verdicts[key] = not not_game(win) and (always_game[win.exe] or registry_games[win.path]
            or contains_any(win.path, GAME_DIRS) or GAME_CLASSES[win.class]
            or has_game_files(win)) and true or false
    end
    return verdicts[key]
end

local function is_fullscreen(hwnd)
    if bit.band(user32.GetWindowLongW(hwnd, -16), 0x00C00000) == 0x00C00000 then
        return false -- есть заголовок окна
    end
    local rect = ffi.new("RECT")
    local info = ffi.new("MONITORINFO")
    info.cbSize = ffi.sizeof(info)
    if user32.GetWindowRect(hwnd, rect) == 0
        or user32.GetMonitorInfoW(user32.MonitorFromWindow(hwnd, 2), info) == 0 then
        return false
    end
    local m = info.rcMonitor
    return rect.left <= m.left and rect.top <= m.top and rect.right >= m.right and rect.bottom >= m.bottom
end

-- Окна самого OBS пропускаем до чтения заголовка: GetWindowText к своему
-- процессу ждёт поток интерфейса и мог бы подвесить OBS.
local own_pid = kernel32.GetCurrentProcessId()

local function window_info(hwnd)
    if hwnd == nil or user32.IsWindowVisible(hwnd) == 0 then return nil end
    if bit.band(user32.GetWindowLongW(hwnd, -20), 0x80) ~= 0 then return nil end -- WS_EX_TOOLWINDOW
    local pid = ffi.new("unsigned long[1]")
    user32.GetWindowThreadProcessId(hwnd, pid)
    if pid[0] == 0 or pid[0] == own_pid then return nil end
    local path, lower = process_path(pid[0])
    if not path then return nil end
    local class = to_utf8(wbuf, user32.GetClassNameW(hwnd, wbuf, 256))
    return {
        hwnd = hwnd, pid = pid[0], path = lower, raw_path = path, class = class:lower(), raw_class = class,
        exe = lower:match("([^\\]+)$"), raw_exe = path:match("([^\\]+)$"),
    }
end

local function find_background_game()
    local hwnd = user32.GetTopWindow(nil)
    while hwnd ~= nil do
        local win = window_info(hwnd)
        if win and is_game(win) then return win end
        hwnd = user32.GetWindow(hwnd, 2) -- GW_HWNDNEXT
    end
    return nil
end

-- Неизвестная программа на весь экран: ждём 3 секунды, чтобы не ловить
-- мелькнувшие оверлеи.
local function is_fullscreen_game(win)
    if not win or not_game(win) or not is_fullscreen(win.hwnd) then
        fullscreen_pid, fullscreen_count = 0, 0
        return false
    end
    fullscreen_count = win.pid == fullscreen_pid and fullscreen_count + 1 or 1
    fullscreen_pid = win.pid
    return fullscreen_count >= FULLSCREEN_TICKS
end

-- ------------------------------------------------------------ Название игры

-- Папка сразу внутри этих - папка игры.
local GAME_ROOTS = {
    ["games"] = true, ["xboxgames"] = true, ["epic games"] = true, ["riot games"] = true,
    ["ea games"] = true, ["origin games"] = true, ["vr"] = true,
}
-- ...кроме папок, название которых ни о чём не говорит.
local VAGUE_DIRS = { ["game"] = true, ["games"] = true, ["vr"] = true }

local function split_path(path)
    local parts = {}
    for part in path:gmatch("[^\\]+") do parts[#parts + 1] = part end
    return parts
end

-- "Blade.&.Sorcery.v2026.07.09" -> "Blade & Sorcery", "Precinct (2025)" -> "Precinct"
local function clean_name(name)
    for _, sign in ipairs({ "™", "®", "©" }) do name = name:gsub(sign, "") end
    name = name:gsub("%s*%(%d%d%d%d%)", ""):gsub("[%. _]v%d[%d%.]*.*$", "")
    if not name:find(" ") and name:find("%.") then
        name = name:gsub("%-%a+$", ""):gsub("%.", " ") -- "Helldivers.2-Group"
    end
    name = name:gsub('[<>:"/\\|%?%*%%%c]', ""):gsub("_", " "):gsub("%s+", " ")
    name = name:gsub("^ ", ""):gsub("[ %.]+$", "")
    return name ~= "" and name or nil
end

-- Папка в Steam может называться иначе, чем игра (CS2 лежит в "Counter-Strike
-- Global Offensive"), поэтому название берём из манифеста.
local function steam_name(library, folder)
    local dir = obs.os_opendir(library)
    if dir == nil then return nil end
    local name
    repeat
        local entry = obs.os_readdir(dir)
        if entry and entry.d_name:find("^appmanifest_%d+%.acf$") then
            local file = io.open(library .. "\\" .. entry.d_name, "r")
            if file then
                local text = file:read("*a")
                file:close()
                local installdir = text:match('"installdir"%s+"([^"]+)"')
                if installdir and installdir:lower() == folder:lower() then
                    name = text:match('"name"%s+"([^"]+)"')
                end
            end
        end
    until not entry or name
    obs.os_closedir(dir)
    return name
end

local function game_name(win, title)
    local raw, low = split_path(win.raw_path), split_path(win.path)
    for i = 1, #low - 3 do
        if low[i] == "steamapps" and low[i + 1] == "common" then
            return clean_name(steam_name(table.concat(raw, "\\", 1, i), raw[i + 2]) or raw[i + 2])
        end
    end
    if win.exe == "javaw.exe" or win.exe == "java.exe" then return "Minecraft" end
    for i = 1, #low - 2 do
        if GAME_ROOTS[low[i]] and not VAGUE_DIRS[low[i + 1]] then return clean_name(raw[i + 1]) end
    end
    return clean_name(title) or clean_name((win.raw_exe:gsub("%.%w+$", "")))
end

-- ----------------------------------------------------------- Источник в OBS

local function encode(str)
    return (str:gsub("#", "#22"):gsub(":", "#3A"))
end

local function window_title(win)
    return to_utf8(wbuf, user32.GetWindowTextW(win.hwnd, wbuf, 1024))
end

local function window_string(win, title)
    return encode(title) .. ":" .. encode(win.raw_class) .. ":" .. encode(win.raw_exe)
end

local function apply(window)
    if window == applied then return end
    local src = obs.obs_get_source_by_name(source_name)
    if src == nil then
        source_misses = source_misses + 1
        if source_misses == 10 then
            log("Источник '" .. source_name .. "' не найден. Проверьте имя в настройках скрипта.")
        end
        return
    end
    source_misses = 0
    local settings = obs.obs_data_create()
    obs.obs_data_set_string(settings, "window", window)
    obs.obs_data_set_int(settings, "priority", PRIORITY_EXE)
    obs.obs_source_update(src, settings)
    obs.obs_data_release(settings)
    obs.obs_source_release(src)
    applied = window
    log(window == "" and "Игры нет, источник отключён" or ("Пишу звук игры: " .. target.raw_exe))
end

-- ------------------------------------------------------------- Папки клипов

local DESKTOP = "Desktop" -- сюда идёт всё, что снято без игры

local clip_applied, clip_stale = nil, true
local record_name = nil -- игра, которая шла во время записи

local function update_clip_path()
    local name = target and target.name or DESKTOP
    if name == clip_applied and not clip_stale then return end

    local output = obs.obs_frontend_get_replay_buffer_output()
    if output == nil then return end
    local config = obs.obs_frontend_get_profile_config()
    local dir = obs.obs_frontend_get_current_record_output_path()
    local format = obs.config_get_string(config, "Output", "FilenameFormatting")

    local settings = obs.obs_data_create()
    obs.obs_data_set_string(settings, "directory", dir .. "/" .. name)
    obs.obs_data_set_string(settings, "format", name .. " " .. format)
    obs.obs_output_update(output, settings)
    obs.obs_data_release(settings)
    obs.obs_output_release(output)
    clip_applied, clip_stale = name, false
    log("Повторы: " .. name)
end

-- Обычная запись переносится в папку игры, когда закончится: игру могли
-- запустить уже после начала записи.
local function move_recording(name)
    local path = obs.obs_frontend_get_last_recording()
    local dir, file, ext = path:match("^(.*)[/\\]([^/\\]+)(%.%w+)$")
    dir = dir .. "/" .. name
    obs.os_mkdirs(dir)
    local new, n = dir .. "/" .. file .. ext, 1
    while obs.os_file_exists(new) do
        n = n + 1
        new = dir .. "/" .. file .. " (" .. n .. ")" .. ext
    end
    log((obs.os_rename(path, new) == 0 and "Запись: " or "Не удалось перенести запись в ") .. new)
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_REPLAY_BUFFER_STARTED then
        clip_stale = true -- при запуске буфера OBS возвращает свои папку и имя
    elseif event == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED then
        move_recording(record_name or target and target.name or DESKTOP)
        record_name = nil
    end
end
local function check()
    refresh_registry()
    local win = window_info(user32.GetForegroundWindow())
    local game = win and is_game(win) and win or nil

    if not game then
        if target and not process_alive(target.pid) then target = nil end
        if not target then
            game = find_background_game() or (is_fullscreen_game(win) and win) or nil
        end
    end

    -- То же окно - ничего не трогаем: смена заголовка не должна рвать звук.
    if game and not (target and target.pid == game.pid and user32.IsWindow(target.hwnd) ~= 0) then
        local title = window_title(game)
        game.window = window_string(game, title)
        game.name = game_name(game, title)
        target = game
    end
    apply(target and target.window or "")
    update_clip_path()
    if target and not record_name and obs.obs_frontend_recording_active() then
        record_name = target.name
    end
end

-- ---------------------------------------------------------------- Интерфейс

local function parse_exes(str)
    local set = {}
    for exe in str:lower():gmatch("[^,;\r\n]+") do
        exe = exe:match("^%s*(.-)%s*$")
        if exe ~= "" then set[exe] = true end
    end
    return set
end

function script_description()
    return "Направляет источник «Захват звука приложения» на запущенную игру, какой бы она ни была, " ..
           "и раскладывает повторы и записи по папкам игр.\n\n" ..
           "Имена exe в списках пишите через запятую, например: game.exe, other.exe"
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "source_name", "Звук игры")
end

function script_properties()
    local props = obs.obs_properties_create()
    obs.obs_properties_add_text(props, "source_name", "Источник", obs.OBS_TEXT_DEFAULT)
    obs.obs_properties_add_text(props, "always_game", "Всегда игра", obs.OBS_TEXT_DEFAULT)
    obs.obs_properties_add_text(props, "never_game", "Никогда не игра", obs.OBS_TEXT_DEFAULT)
    return props
end

function script_update(settings)
    source_name = obs.obs_data_get_string(settings, "source_name")
    always_game = parse_exes(obs.obs_data_get_string(settings, "always_game"))
    never_game = parse_exes(obs.obs_data_get_string(settings, "never_game"))
    verdicts, target, applied = {}, nil, nil
end

function script_load(settings)
    obs.timer_add(check, CHECK_MS)
    obs.obs_frontend_add_event_callback(on_event)
end

function script_unload()
    obs.timer_remove(check)
    obs.obs_frontend_remove_event_callback(on_event)
end

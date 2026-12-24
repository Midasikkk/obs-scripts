-- obs-discord-tray.lua
-- Подключает источник "Discord", когда сам Discord спрятан в трей.
--
-- OBS находит программу только по видимому окну, а у Discord в трее его нет.
-- Поэтому скрипт на пару секунд показывает окно Discord полностью прозрачным,
-- ждёт, пока OBS подключится, и прячет обратно. Дальше звук пишется и из
-- трея, до перезапуска Discord или OBS, и тогда всё повторяется.
--
-- Сворачивать окно вместо этого нельзя: спрятанный свёрнутым Discord потом не
-- открывается с ярлыка.

local obs = obslua
local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
void *FindWindowExA(void *parent, void *after, const char *class, const char *title);
int IsWindowVisible(void *hwnd);
void *GetForegroundWindow(void);
int IsHungAppWindow(void *hwnd);
long SetWindowLongW(void *hwnd, int index, long value);
int SetLayeredWindowAttributes(void *hwnd, unsigned long key, unsigned char alpha, unsigned long flags);
int SetWindowPos(void *hwnd, void *after, int x, int y, int cx, int cy, unsigned int flags);
int GetWindowTextLengthW(void *hwnd);
long GetWindowLongW(void *hwnd, int index);
unsigned long GetWindowThreadProcessId(void *hwnd, unsigned long *pid);
void *OpenProcess(unsigned long access, int inherit, unsigned long pid);
int QueryFullProcessImageNameA(void *process, unsigned long flags, char *buf, unsigned long *len);
int CloseHandle(void *handle);
]]
local user32 = ffi.load("user32")
local kernel32 = ffi.load("kernel32")

local SOURCE = "Discord"
local HIDDEN_TICKS = 5  -- столько секунд ждём: вдруг Discord только запускается
local ATTACH_TICKS = 10 -- столько секунд даём OBS (он пробует раз в 3 секунды)
local PAUSE_TICKS = 60  -- пауза после неудачи

-- SWP_NOSIZE | SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS
local SWP = 0x0001 + 0x0002 + 0x0004 + 0x0010 + 0x4000
local SWP_SHOWWINDOW, SWP_HIDEWINDOW = 0x0040, 0x0080

local shown = nil -- окно, которое показал скрипт
local style = 0   -- его стиль до этого
local hiding = false
local ticks = 0

local function log(msg)
    obs.script_log(obs.LOG_INFO, "[discord-tray] " .. msg)
end

local function is_discord(hwnd)
    local pid = ffi.new("unsigned long[1]")
    user32.GetWindowThreadProcessId(hwnd, pid)
    local process = kernel32.OpenProcess(0x1000, 0, pid[0]) -- PROCESS_QUERY_LIMITED_INFORMATION
    if process == nil then return false end
    local buf, len = ffi.new("char[1024]"), ffi.new("unsigned long[1]", 1024)
    local ok = kernel32.QueryFullProcessImageNameA(process, 0, buf, len)
    kernel32.CloseHandle(process)
    return ok ~= 0 and ffi.string(buf, len[0]):lower():find("\\discord%.exe$") ~= nil
end

-- Спрятанное окно Discord. Если есть видимое, OBS справится сам.
local function hidden_window()
    local hidden = nil
    local hwnd = user32.FindWindowExA(nil, nil, "Chrome_WidgetWin_1", nil)
    while hwnd ~= nil do
        local tool = bit.band(user32.GetWindowLongW(hwnd, -20), 0x80) ~= 0 -- WS_EX_TOOLWINDOW
        if not tool and user32.GetWindowTextLengthW(hwnd) > 0 and is_discord(hwnd) then
            if user32.IsWindowVisible(hwnd) ~= 0 then return nil end
            hidden = hidden or hwnd
        end
        hwnd = user32.FindWindowExA(nil, hwnd, "Chrome_WidgetWin_1", nil)
    end
    return hidden
end

local function is_hooked(source)
    local cd = obs.calldata_create()
    obs.proc_handler_call(obs.obs_source_get_proc_handler(source), "get_hooked", cd)
    local hooked = obs.calldata_bool(cd, "hooked")
    obs.calldata_destroy(cd)
    return hooked
end

local function show_transparent(hwnd)
    shown, style = hwnd, user32.GetWindowLongW(hwnd, -20)
    -- WS_EX_LAYERED | WS_EX_TRANSPARENT: не видно и мышь проходит насквозь
    user32.SetWindowLongW(hwnd, -20, bit.bor(style, 0x80000, 0x20))
    user32.SetLayeredWindowAttributes(hwnd, 0, 0, 2) -- LWA_ALPHA
    user32.SetWindowPos(hwnd, nil, 0, 0, 0, 0, SWP + SWP_SHOWWINDOW)
end

local function hide_again()
    -- Активное окно - значит, Discord успел открыть сам пользователь.
    if user32.GetForegroundWindow() ~= shown then
        user32.SetWindowPos(shown, nil, 0, 0, 0, 0, SWP + SWP_HIDEWINDOW)
    end
    hiding = true
end

local function restore_style()
    user32.SetWindowLongW(shown, -20, style)
    shown, hiding = nil, false
end

local function check()
    if hiding then return restore_style() end -- через секунду, когда окно уже спрятано
    local source = obs.obs_get_source_by_name(SOURCE)
    if source == nil then return end
    local hooked = is_hooked(source)
    obs.obs_source_release(source)

    if shown then
        ticks = ticks + 1
        if not hooked and ticks < ATTACH_TICKS then return end
        hide_again()
        ticks = hooked and 0 or -PAUSE_TICKS
        log(hooked and "Discord подключён из трея" or "Не удалось подключить Discord, повторю через минуту")
    elseif not hooked then
        local hwnd = hidden_window()
        ticks = hwnd and ticks + 1 or 0
        if ticks < HIDDEN_TICKS or user32.IsHungAppWindow(hwnd) ~= 0 then return end
        show_transparent(hwnd)
        ticks = 0
    end
end

function script_description()
    return "Записывает звук Discord, даже если он с самого начала спрятан в трей.\n\n" ..
           "Источник в сцене должен называться «" .. SOURCE .. "»."
end

function script_load(settings)
    obs.timer_add(check, 1000)
end

function script_unload()
    if not shown then return end
    if not hiding then hide_again() end
    restore_style()
end

--- Main-loop watchdog: nothing on Neovim's main thread may block for long.
-- 🧑 2026-12-03 "I press send and it just hangs": a timer every 50 ms notes when it ran late, and `track` times named pieces of work,
-- so the log says what was running during a stall over STALL_MS, and any tracked piece over SLOW_MS.
local M = {}
local STALL_MS, SLOW_MS = 100, 30
M.stalls = 0
local timer, last, current, recent = nil, nil, nil, {}

local function log(...)
    local ok, voice = pcall(require, "zulip.voice")
    if ok and voice.log then pcall(voice.log, ...) end
end

--- Runs `fn(...)` timing it under `label`; logs it when it held the main thread more than SLOW_MS.
function M.track(label, fn, ...)
    local started = vim.uv.hrtime()
    local outer = current
    current = label
    local results = { pcall(fn, ...) }
    current = outer
    local ms = (vim.uv.hrtime() - started) / 1e6
    recent[#recent + 1] = { label = label, ms = ms, at = vim.uv.now() }
    if #recent > 20 then table.remove(recent, 1) end
    if ms > SLOW_MS then
        M.slow = (M.slow or 0) + 1
        log("watchdog: %s held the main thread %.0f ms", label, ms)
    end
    if not results[1] then error(results[2], 0) end
    return unpack(results, 2, table.maxn(results))
end

function M.start()
    if timer then return end
    last = vim.uv.now()
    timer = vim.uv.new_timer()
    timer:start(50, 50, vim.schedule_wrap(function()
        local now = vim.uv.now()
        local late = now - last - 50
        last = now
        if late > STALL_MS then
            M.stalls = M.stalls + 1
            local names = {}
            for _, r in ipairs(recent) do
                if now - r.at < late + 100 and r.ms > 10 then names[#names + 1] = ("%s %.0f ms"):format(r.label, r.ms) end
            end
            log("watchdog: the main loop stalled %d ms; running: %s", late, #names > 0 and table.concat(names, ", ") or "unknown (untracked)")
        end
    end))
end

function M.stop()
    if timer then
        timer:stop()
        timer:close()
        timer = nil
    end
end

return M

--- The sound being played right now (a prompt, a tone, the waiting sound). There is no queue here.
--- 🧑 2026-12-06 "the core owns every sound ... shells only play what the core tells them, and report when it finished. A cancel drains the queue at once":
--- the voice core's one queue (`voice.rs`, action `sound`) decides the order, pauses the reading around a sound and drops what waits on a cancel;
--- `handsfree.lua` carries those actions out through this file. `start(done)` begins a sound and returns a function that stops it; `done()` says it ended.
local M = {}

local cur

--- Play a sound at once. `opts.max_ms`: give up waiting for its end after this long (a sound that never reports its end must not hold the core's line).
function M.play(opts, start)
    -- 🧑 2026-12-22 "random playing loading sound ... just idle. Probably it doesn't even log it": a sound started over a playing one left the old one
    -- (e.g. the looping waiting sound) with no way to stop it: it played on, unlogged, for up to its max_ms. The old one now stops first.
    if cur and not cur.over then
        require("zulip.voice").log("audio: a new sound replaces one still playing: the old one stops")
        local old = cur
        old.finish(); if old.stop then pcall(old.stop) end
    end
    local job = { over = false }
    cur = job
    job.finish = function()
        if job.over then return end
        job.over = true
        if job.timer then job.timer:stop(); job.timer:close(); job.timer = nil end
        if cur == job then cur = nil end
    end
    job.timer = vim.uv.new_timer()
    job.timer:start(opts.max_ms or 8000, 0, vim.schedule_wrap(function() job.finish(); if job.stop then pcall(job.stop) end end))
    local finish = function() job.finish() end
    local ok, stop = pcall(start, finish)
    if ok then job.stop = stop else
        require("zulip.voice").log("audio: a sound failed to start (%s)", tostring(stop))
        job.finish()
    end
    require("zulip.player").paint()
end

--- Stop the sound playing, at once (its `done` follows).
function M.cancel()
    if cur and cur.stop then pcall(cur.stop) end
end

--- The sound playing, or nil.
function M.current() return cur end

--- Always true: the core's queue replaces the actor this file used to be (kept for callers that ask).
function M.available() return true end

return M

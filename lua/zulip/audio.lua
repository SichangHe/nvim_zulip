--- The audio actor: spoken prompts, tones and notification sounds play one at a time, never over the reading.
--- 🧑 2026-12-01 "Notification sound together with the message play playback ... the actor should be in the rust core, and thus the neovim plugin should also get sequential audio playback."
--- The decisions are made in the voice core (`audio.rs`, shared with the web app's `player.mjs`): a job that `holds` pauses the reading while it plays,
--- the reading resumes only when no job is left, and `cancel` drops every queued job at once. This file performs the actions:
--- `start(done)` begins a job's sound and returns a function that stops it; `done()` says it ended.
local core = require("zulip.core")
local M = {}

local ENQUEUE, DONE, CANCEL = 0, 1, 2
local PLAY, STOP, DROP, PAUSE_MSG, RESUME_MSG = 0, 1, 2, 3, 4
local jobs, next_id = {}, 1

--- The core's actor, or nil when the library lacks it (an older release): sounds then play at once, as before.
local function lib()
    local ok, l = pcall(core.lib)
    if not ok then return nil end
    if M.h == nil then
        local has = pcall(function() return l.au_new end)
        M.h = has and l.au_new() or false
    end
    return M.h and l or nil
end

local function message_state()
    local run = require("zulip.player").run
    local player = require("zulip.player")
    local playing = run ~= nil and not player.held() and not player.paused() and (run.state == "playing" or run.state == "loading")
    return playing and 1 or 0, (run ~= nil and not player.paused()) and 1 or 0
end

local function step(l, tag, id, holds)
    local playing, may_resume = message_state()
    local n = l.au_step(M.h, tag, id or 0, holds and 1 or 0, playing, may_resume)
    local acts = {}
    for i = 0, n - 1 do
        acts[#acts + 1] = { l.au_kind(i), l.au_id(i) }
    end
    for _, act in ipairs(acts) do
        local kind, job = act[1], jobs[act[2]]
        if kind == PLAY and job then
            local player = require("zulip.player")
            job.finish = function()
                if job.over then return end
                job.over = true
                if job.timer then job.timer:stop(); job.timer:close(); job.timer = nil end
                jobs[job.id] = nil
                step(l, DONE, job.id)
            end
            -- a sound that never reports its end must not block the line forever
            job.timer = vim.uv.new_timer()
            job.timer:start(job.max_ms, 0, vim.schedule_wrap(job.finish))
            local ok, stop = pcall(job.start, job.finish)
            if ok then job.stop = stop else
                require("zulip.voice").log("audio: a sound failed to start (%s)", tostring(stop))
                job.finish()
            end
            player.paint()
        elseif kind == STOP and job and job.stop then
            pcall(job.stop)
        elseif kind == DROP and job then
            require("zulip.voice").log("audio: sound %d dropped before it played", job.id)
            jobs[job.id] = nil
            if job.dropped then job.dropped() end
        elseif kind == PAUSE_MSG then
            require("zulip.player").hold("actor")
        elseif kind == RESUME_MSG then
            require("zulip.player").release("actor")
        end
    end
end

--- Whether the loaded voice core has the actor (a release from before it does not: sounds then play at once).
function M.available()
    return lib() ~= nil
end

--- Queue a sound. `opts.holds`: pause the reading while it plays; `opts.max_ms`: give up waiting for its end after this long;
--- `opts.dropped()`: it was cancelled before it played. `start(done)` returns `stop()`.
function M.enqueue(opts, start)
    local l = lib()
    if not l then
        local stop = start(function() end)
        return
    end
    local job = { id = next_id, start = start, max_ms = opts.max_ms or 8000, dropped = opts.dropped }
    next_id = next_id + 1
    jobs[job.id] = job
    step(l, ENQUEUE, job.id, opts.holds)
end

--- Drop every queued sound and stop the one playing, at once.
function M.cancel()
    local l = lib()
    if l then step(l, CANCEL) end
end

--- The sound playing, or nil.
function M.current()
    local l = lib()
    local id = l and l.au_current(M.h)
    return id == id and jobs[id] or nil
end

return M

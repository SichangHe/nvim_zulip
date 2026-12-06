-- Where the time goes between asking for speech and hearing it: one log line per step on one monotonic clock (`vim.uv.now()`),
-- then a `play-start: total N ms (...)` summary. "first audio" is approximate: the player's first stderr output, not a measured sample.
local M = {}

local cur = nil

local function log(...)
    require("zulip.voice").log(...)
end

--- Start timing a play (replacing an unfinished one, which is logged as abandoned).
function M.begin(what)
    if cur and not cur.done then
        log("play-start: abandoned before first audio (%s)", cur.what)
    end
    cur = { what = what, t0 = vim.uv.now(), at = {} }
    log("play-start +0 ms: play requested (%s)", what)
    cur.at.requested = 0
end

--- Whether a play is being timed and has not reached first audio.
function M.active()
    return cur ~= nil and not cur.done
end

--- Log step `key` (`label`, `detail`) of the current play, once.
function M.mark(key, label, detail)
    if not M.active() or cur.at[key] then
        return
    end
    local ms = vim.uv.now() - cur.t0
    cur.at[key] = ms
    log("play-start +%d ms: %s%s", ms, label, detail and (" (" .. detail .. ")") or "")
end

--- The summary line of the current play; later `mark`s are ignored.
function M.finish()
    if not M.active() then
        return
    end
    local a = cur.at
    local function span(from, to)
        return (a[from] and a[to]) and (a[to] - a[from]) or nil
    end
    local parts = {}
    for _, p in ipairs({
        { "pre", span("requested", "queued") }, { "queue", span("queued", "started") }, { "tts", span("started", "finished") },
        { "read", span("finished", "read") }, { "prep", span("read", "spawned") }, { "spawn-to-first-audio~", span("spawned", "first_audio") },
    }) do
        if p[2] then
            parts[#parts + 1] = ("%s %d"):format(p[1], p[2])
        end
    end
    log("play-start: total %d ms (%s)", a.first_audio or 0, table.concat(parts, ", "))
    cur.done = true
end

return M

--- Which message plays next and how big a speech request is: the voice core decides (`zulip-voice/core/src/plan.rs`, `pace.rs`), the same code the web app runs as WASM.
--- This module lists the messages of the conversation shown and returns what the core says; a library from before it (no `plan_step`) is `available() == false` and the caller keeps its old rule.
local ffi = require("ffi")
local core = require("zulip.core")
local M = {}

--- Whether the loaded voice core library has `plan.rs` and `pace.rs`.
function M.available()
    local ok, lib = pcall(core.lib)
    return ok and pcall(function() return lib.plan_step end) and pcall(function() return lib.plan_out end) and pcall(function() return lib.pace_batch end) or false
end

local function run(head, msgs)
    local lib = core.lib()
    local lines = { head }
    for _, m in ipairs(msgs) do lines[#lines + 1] = ("%d %d %d %d"):format(m.id, m.mine and 1 or 0, m.read and 1 or 0, m.chunks) end
    local text = table.concat(lines, "\n")
    local n = lib.plan_step(text, #text)
    return n > 0 and ffi.string(lib.plan_out(), n) or ""
end

local function at(a) return a and ("%d %d"):format(a.id, a.idx) or "- -" end

--- The reading that starts at chunk `idx` of message `id` through the later messages of others: `{ { id, idx }, ... }`.
--- `msgs`: `{ { id, mine, read, chunks }, ... }` of the conversation.
function M.queue(msgs, id, idx, unread_only)
    local out = {}
    for line in run(("Q %d %d %d"):format(id, idx or 0, unread_only and 1 or 0), msgs):gmatch("[^\n]+") do
        local i, c = line:match("^(%d+) (%d+)$")
        if i then out[#out + 1] = { id = tonumber(i), idx = tonumber(c) } end
    end
    return out
end

--- What autoplay reads: the unread messages of others (nothing older than the newest read one), `{ id, idx }` each.
function M.unread(msgs)
    local out = {}
    for line in run(("A - - 0 0 - -"), msgs):gmatch("[^\n]+") do
        local i, c = line:match("^Q (%d+) (%d+)$")
        if i then out[#out + 1] = { id = tonumber(i), idx = tonumber(c) } end
    end
    return out
end

--- A skip: `opts` `{ whole, dir, played_ms, from, heard, anchor }` (`from`, `heard`: `{ id, idx }`; `anchor`: a message id).
--- Returns `{ kind = "to", id, idx }`, or `{ kind = "end" | "none" | "nothing" }`.
function M.jump(msgs, opts)
    local head = ("J %d %d %d %s 0 0 %s %s"):format(opts.whole and 1 or 0, opts.dir, opts.played_ms or 0, at(opts.from), at(opts.heard), opts.anchor and tostring(opts.anchor) or "-")
    local f = vim.split(run(head, msgs), " ")
    if f[1] == "To" then return { kind = "to", id = tonumber(f[2]), idx = tonumber(f[3]) } end
    return { kind = f[1] == "End" and "end" or f[1] == "NoEarlier" and "none" or "nothing" }
end

--- How many of the chunks with these text lengths go into one speech request; `mode`: 0 service, 1 tight budget, 2 local speech, 3 local speech for the chunk played at once.
function M.batch(lens, mode)
    local text = table.concat(lens, " ")
    return core.lib().pace_batch(text, #text, mode)
end

return M

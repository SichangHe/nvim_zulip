--- Batching of the `read` flag requests: the voice core queues the ids and says when to send (`zulip-voice/core/src/flags.rs`), the same code the web app runs as WASM.
--- The caller (`conversation.lua`) gives the ids `reads.lua` says are read; this sends exactly the batches the core asks for, answers it, and runs its one timer.
local ffi = require("ffi")
local core = require("zulip.core")
local api = require("zulip.api")
local M = {}

local TAG = { add = 0, tick = 1, flush = 2, sent = 3, forget = 4, restore = 5 }
local handle, timer

--- Whether the loaded voice core library has the flag queue (a library from before it: the caller batches as it did).
function M.available()
    local ok, lib = pcall(core.lib)
    return ok and pcall(function() return lib.fq_new end) and pcall(function() return lib.fq_step end) and pcall(function() return lib.fq_out end) or false
end

local step
local function run(out)
    if timer then timer:stop() end
    if out.wake then
        timer = timer or vim.uv.new_timer()
        timer:start(out.wake, 0, vim.schedule_wrap(function() run(step(TAG.tick)) end))
    end
    if #out.send == 0 then return end
    local began = vim.uv.now()
    api.request("POST", "/messages/flags", { messages = out.send, op = "add", flag = "read" }, function(err)
        require("zulip.voice").log("flags: marked %d read in %d ms%s", #out.send, vim.uv.now() - began, err and (" (failed: " .. err .. "; the core asks again)") or "")
        run(step(TAG.sent, {}, not err))
    end, nil, "background")
end

function step(tag, ids, ok)
    local lib = core.lib()
    handle = handle or lib.fq_new()
    local text = table.concat(ids or {}, " ")
    local n = lib.fq_step(handle, tag, text, #text, ok and 1 or 0, core.now())
    local lines = vim.split(ffi.string(lib.fq_out(), n), "\n", { plain = true })
    return { send = vim.tbl_map(tonumber, vim.split(lines[1] or "", " ", { trimempty = true })), wake = lines[2] ~= "-" and tonumber(lines[2]) or nil }
end

--- Queue `ids` to be flagged read.
function M.add(ids)
    run(step(TAG.add, ids))
end

--- Send what waits now, whatever the batch delay.
function M.flush()
    run(step(TAG.flush))
end

return M

--- The mark-read policy lives in the voice core (`zulip-voice/core/src/reads.rs`): this module tells it what the buffers show and returns the ids it says to flag read.
--- The caller sends the Zulip request for exactly those ids and decides nothing: reading or hearing (`heard`), the cursor passing (`past`) and a hand mark (`hand`) are the only reasons.
local ffi = require("ffi")
local core = require("zulip.core")
local M = {}

local TAG = { known = 0, arrived = 1, deleted = 2, heard = 3, past = 4, hand = 5, sent = 6, remote = 7, unmarked = 8 }
local handle
local known = {} -- message id -> read, as the core knows it

local function step(tag, id, thread, read, at, text)
    local lib = core.lib()
    handle = handle or lib.rd_new()
    text = text or ""
    local n = lib.rd_step(handle, tag, text, #text, id or 0, thread or 0, read and 1 or 0, at or 0)
    local ids = {}
    for s in (n > 0 and ffi.string(lib.rd_out(), n) or ""):gmatch("%d+") do ids[#ids + 1] = tonumber(s) end
    return ids
end

--- Tells the core which messages of `shown` (buffer `buf`) are unread now: new ones, ones read elsewhere, ones whose mark failed.
local function sync(buf, shown)
    for _, m in ipairs(shown.messages) do
        local read = not shown.unread[m.id]
        local was = known[m.id]
        if was == nil then
            step(TAG.known, m.id, buf, read, (m.timestamp or 0) * 1000, m.content)
        elseif was ~= read then
            step(read and TAG.remote or TAG.unmarked, m.id)
        end
        known[m.id] = read
    end
end

--- Whether the voice core library has the policy (a library from before it lacks `rd_*`: the caller then decides as it did).
function M.available()
    local ok, lib = pcall(core.lib)
    return ok and pcall(function() return lib.rd_new end) and pcall(function() return lib.rd_step end) and pcall(function() return lib.rd_out end)
end

--- `what`: "heard", "past" or "hand" for message `id` of `shown`; returns the ids to flag read (also every earlier unread one of the thread) and clears them in `shown.unread`.
function M.mark(what, buf, shown, id)
    sync(buf, shown)
    local ids = step(TAG[what], id)
    for _, i in ipairs(ids) do
        known[i] = true
        shown.unread[i] = nil
    end
    return ids
end

local function now_ms() return os.time() * 1000 end

--- An agent message was deleted (call before it leaves `shown`): the core counts a replacement of a read message that is already here read; returns the ids to flag.
function M.deleted(buf, shown, id)
    if not M.available() then return {} end
    sync(buf, shown)
    known[id] = nil
    local ids = step(TAG.deleted, id, nil, nil, now_ms())
    for _, i in ipairs(ids) do known[i] = true; shown.unread[i] = nil end
    return ids
end

--- A new agent message (already in `shown`): the core counts it read when it replaces a read message deleted just before (a repost of what was heard); returns the ids to flag.
function M.arrived(buf, shown, message)
    if not M.available() then return {} end
    local read = not shown.unread[message.id]
    local ids = step(TAG.arrived, message.id, buf, read, now_ms(), message.content)
    known[message.id] = read
    for _, i in ipairs(ids) do known[i] = true; shown.unread[i] = nil end
    return ids
end

--- A new unread message of others (not yet in `shown`): whether the core counts it read as the repost of a read message deleted just before.
function M.arrived_new(buf, message)
    if not M.available() then return false end
    local ids = step(TAG.arrived, message.id, buf, false, now_ms(), message.content)
    for _, i in ipairs(ids) do known[i] = true end
    return vim.list_contains(ids, message.id)
end

return M

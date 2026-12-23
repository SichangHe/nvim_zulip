--- The read state lives in the voice core (`zulip-voice/core/src/read.rs`: the mark-read policy of `reads.rs` and the flag queue of `flags.rs`, one owner).
--- This module tells it facts, shows read exactly the ids it says, sends exactly its one request and runs its one timer; it decides nothing and keeps no batching.
--- Reading or hearing (`heard`), the cursor passing (`past`), a hand mark (`hand`) and a later message starting (`started`) are the only reasons.
local ffi = require("ffi")
local core = require("zulip.core")
local api = require("zulip.api")
local M = {}

local TAG = { known = 0, arrived = 1, deleted = 2, heard = 3, past = 4, hand = 5, sent = 6, remote = 7, unmarked = 8, own = 9, catch_up = 10, started = 11, tick = 12, flush = 13, answered = 14, forget = 15, restore = 16, vanished = 17 }
local handle, timer
local known = {} -- message id -> read, as the core knows it
--- Every id read here that the server has not confirmed (the core's `persist`).
M.pending = {}

local function nums(s)
    local t = {}
    for x in (s or ""):gmatch("%d+") do t[#t + 1] = tonumber(x) end
    return t
end

local run
--- One event to the core; carries out what it answers and returns the ids read now.
local function step(tag, id, thread, read, at, text)
    local lib = core.lib()
    handle = handle or lib.rs_new()
    text = text or ""
    local n = lib.rs_step(handle, tag, text, #text, id or 0, thread or 0, read and 1 or 0, at or 0, core.now())
    local lines = vim.split(n > 0 and ffi.string(lib.rs_out(), n) or "\n\n-\n\n-", "\n", { plain = true })
    return run({ read = nums(lines[1]), send = nums(lines[2]), wake = tonumber(lines[3]), persist = nums(lines[4]), anchor = tonumber(lines[5]) })
end

--- Shows the ids read in every buffer (the cached flags a re-render reads, too: else the next event, the human's own reply, would show a heard message unread again
--- and it would be read again; human log 2026-12-11 16:35:34), sends the core's request, keeps its timer.
function run(o)
    if #o.read > 0 then
        local set = {}
        for _, id in ipairs(o.read) do set[id] = true; known[id] = true end
        local ok, conversation = pcall(require, "zulip.conversation")
        for _, shown in pairs(ok and conversation.shown or {}) do
            for _, m in ipairs(shown.messages or {}) do
                if set[m.id] then
                    shown.unread[m.id] = nil
                    if not vim.list_contains(m.flags or {}, "read") then m.flags = vim.list_extend(vim.list_slice(m.flags or {}), { "read" }) end
                end
            end
        end
    end
    M.pending = o.persist
    timer = timer or vim.uv.new_timer()
    timer:stop()
    if o.wake then timer:start(o.wake, 0, vim.schedule_wrap(function() step(TAG.tick) end)) end
    if #o.send > 0 then
        local ids, began = o.send, vim.uv.now()
        api.request("POST", "/messages/flags", { messages = ids, op = "add", flag = "read" }, function(err)
            require("zulip.voice").log("reads: marked %d read in %d ms%s", #ids, vim.uv.now() - began, err and (" (failed, the core asks again: " .. err .. ")") or "")
            vim.schedule(function() step(TAG.answered, nil, nil, not err) end)
        end)   -- not "background": after a lost connection the retries had used up that half of the call cap, and a heard message stayed unread for a minute (playtest 2026-12-23)
    end
    return o.read
end

--- Tells the core which messages of `shown` (buffer `buf`) are unread now: new ones, ones read elsewhere.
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

--- `what`: "heard", "past" or "hand" for message `id` of `shown`; returns the ids read (also every earlier unread one of the thread).
function M.mark(what, buf, shown, id)
    sync(buf, shown)
    return step(TAG[what], id)
end

--- A chunk of message `id` of `shown` started playing: the core reads the earlier unread messages of its thread.
function M.started(buf, shown, id)
    sync(buf, shown)
    return step(TAG.started, id)
end

local function now_ms() return os.time() * 1000 end

--- An agent message was deleted (call before it leaves `shown`): a replacement of a read message already here counts read; the id is no longer ours to send.
function M.deleted(buf, shown, id)
    sync(buf, shown)
    known[id] = nil
    return step(TAG.deleted, id, nil, nil, now_ms())
end

--- A new unread message of others (not yet in `shown`): whether the core counts it read as the repost of a read message deleted just before.
function M.arrived_new(buf, message)
    local ids = step(TAG.arrived, message.id, buf, false, now_ms(), message.content)
    known[message.id] = vim.list_contains(ids, message.id)
    return known[message.id]
end

--- An agent message gone from the server's history whose deletion was never heard (call before it leaves `shown`): its replacement, here or later, may count read.
function M.vanished(buf, shown, id)
    sync(buf, shown)
    known[id] = nil
    return step(TAG.vanished, id)
end

--- What a reload of a thread's history means, the core's (`reads::reload`, the web's too): `prev` the ids shown before (nil: the first view: nothing is new),
--- `got` the ids now, `from` the oldest id the fetch covers (nil: only newer messages were fetched). Returns the vanished ids and the arrived ids.
function M.reload(prev, got, from)
    local text = (prev and table.concat(prev, " ") or "-") .. "\n" .. table.concat(got, " ") .. "\n" .. (from and tostring(from) or "-")
    local lib = core.lib()
    local n = lib.rs_reload(text, #text)
    local lines = vim.split(n > 0 and ffi.string(lib.rs_out(), n) or "\n", "\n", { plain = true })
    return nums(lines[1]), nums(lines[2])
end

--- Send what waits now (the editor quits, a test).
function M.flush() step(TAG.flush) end

--- Ids an earlier run read and the server had not confirmed (`M.pending` carried across a live reload).
function M.restore(ids) if ids and #ids > 0 then step(TAG.restore, nil, nil, nil, nil, table.concat(ids, " ")) end end

--- Stops the retry timer (live reload: the new module keeps its own; the old one left running was a duplicate timer, CI reload.lua).
function M.stop() if timer then timer:stop(); timer:close(); timer = nil end end

return M

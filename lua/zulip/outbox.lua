--- The nvim shell of the voice core's outgoing queue (`core/src/send.rs`): it POSTs, fetches the newest messages of a thread when the core asks to check,
--- and reports what happened. Whether to post, check, wait or give up, the order, the dedupe and the retry timing are the core's.
--- The core's persisted records are kept per site and user by `outbox_store` and handed back at the next start.
local api = require("zulip.api")
local core = require("zulip.core")
local ffi = require("ffi")
local M = {}

local RS, US = "\30", "\31"
local store = require("zulip.outbox_store")
local poll, stopped
local items, handle, timer = {}, nil, nil

-- The core needs epoch timestamps for server comparisons and elapsed time for deadlines.
local epoch_ms
local function now_ms()
    if not epoch_ms then
        local s, us = vim.uv.gettimeofday()
        epoch_ms = s * 1000 + math.floor(us / 1000) - core.now()
    end
    return epoch_ms + core.now()
end

--- The thread a message goes to, as the core's key: `s:STREAM_ID:TOPIC` or `d:USER_IDS`.
function M.key_of(params)
    return params.type == "stream" and ("s:%s:%s"):format(params.to, params.topic) or ("d:" .. table.concat(params.to, ","))
end
local function params_of(key, content)
    local stream, topic = key:match("^s:(%d+):(.*)$")
    if stream then
        return { type = "stream", to = tonumber(stream), topic = topic, content = content, read_by_sender = true }
    end
    local ids = {}
    for id in key:gmatch("%d+") do ids[#ids + 1] = tonumber(id) end
    return { type = "direct", to = ids, content = content, read_by_sender = true }
end

local step

local act = {}
-- The core takes 30 s without an answer (`POST_DEADLINE_MS`) for "it may have arrived", looks for the message and posts it again. A post that still waited for the call cap then
-- went out as well: the same reply twice (playtest 2026-12-23). One that has not started after `WAIT_MS` is withdrawn and reported as not sent; one that started ends within `POST_S`.
local WAIT_MS, POST_S = 12000, 15
function act.post(id)
    local it = items[id]
    if not it then return end
    local job, over
    vim.defer_fn(function()
        if over or not job or job.started_at then return end
        over = true
        job:kill(15)
        step(2, id, 1, 0)
    end, M.wait_ms or WAIT_MS)
    job = api.request("POST", "/messages", it.params, function(err, reply, offline, code)
        if over then return end
        over = true
        it.err = err
        it.fatal = err ~= nil and code ~= nil and not offline and code ~= "RATE_LIMIT_HIT"
        -- 🧑 2026-12-04 "old messages are re-posted again and again": only an answer from Zulip itself is a refusal; no answer means the post may have arrived
        step(2, id, err and (it.fatal and 2 or (code == "RATE_LIMIT_HIT" and 1 or 3)) or 0, reply and reply.id or 0)
    end, POST_S, "send")
end
function act.check(id)
    local it = items[id]
    if not it then return end
    local p = it.params
    local narrow = p.type == "stream" and { { operator = "channel", operand = p.to }, { operator = "topic", operand = p.topic } } or { { operator = "dm", operand = p.to } }
    api.request("GET", "/messages", { narrow = narrow, anchor = "newest", num_before = 50, num_after = 0, apply_markdown = false }, function(err, reply)
        local list = {}
        for _, m in ipairs(not err and reply.messages or {}) do
            list[#list + 1] = table.concat({ m.id, m.sender_id == (api.account or {}).user_id and 1 or 0, m.timestamp, m.content }, US)
        end
        step(3, id .. (#list > 0 and RS or "") .. table.concat(list, RS), err and 1 or 0)
    end, POST_S, "send")
end
function act.state(id, name)
    local it = items[id]
    if it and it.on_state then it.on_state(it, name) end
    if name == "sent" or name == "cancelled" or name == "refused-duplicate" then items[id] = nil end
end
function act.timer(ms)
    if timer then timer:stop() else timer = vim.uv.new_timer() end
    timer:start(ms, 0, vim.schedule_wrap(function() step(1, "", 1) end))
end
function act.restored(id, key, _, text)
    items[id] = { id = id, params = params_of(key, text), name = key, on_state = M.on_restored }
end

--- One event for the core; carries out the actions it gives.
function step(tag, text, a, b)
    if stopped then return end
    local lib = core.lib()
    handle = handle or lib.snd_new()
    local n = lib.snd_step(handle, tag, text, #text, a or 0, b or 0, now_ms())
    local actions = vim.split(n > 0 and ffi.string(lib.snd_out(), n) or "", RS, { plain = true })
    local prefix = "persist" .. US
    for _, rec in ipairs(actions) do
        if vim.startswith(rec, prefix) then
            local ok, err = pcall(store.persist, rec:sub(#prefix + 1))
            if not ok then
                if tag ~= 0 then error(err) end
                -- The core has already queued this submission, but no POST has started.
                local id = text:match("^[^\31]+")
                lib.snd_step(handle, 6, id, #id, 0, 0, now_ms())
                items[id] = nil
                return err
            end
        end
    end
    for _, rec in ipairs(actions) do
        local f = vim.split(rec, US, { plain = true })
        if tag == 8 and f[1] == "check" then
            -- A POST queued for up to WAIT_MS can still reach Zulip after exit, at most POST_S of client time left.
            local sent_ms = tonumber(vim.split(text, US, { plain = true })[4]) or 0
            local delay_ms = math.min(POST_S * 1000, sent_ms + WAIT_MS + POST_S * 1000 - now_ms())
            if delay_ms > 0 then
                items[f[2]].check_timer = vim.defer_fn(function() act.check(f[2]) end, delay_ms)
            else
                act.check(f[2])
            end
        elseif act[f[1]] then
            act[f[1]](unpack(f, 2))
        end
    end
end

local function draft_target(p, name)
    local stream = p.type == "stream"
    return { key = stream and (p.to .. "/" .. p.topic:lower()) or table.concat(p.to, ","),
        name = name, topic = p.topic, stream_id = stream and p.to or nil, user_ids = not stream and p.to or nil }
end

--- A message restored from an earlier run.
function M.on_restored(it, name)
    if name == "sent" then
        vim.notify("zulip: queued message sent to " .. it.name)
    elseif name == "failed" and it.fatal then
        local conv, p = require("zulip.conversation"), it.params
        local target = draft_target(p, it.name)
        conv.compose(conv.convs[target.key] or target, vim.split(p.content, "\n"), true)
        vim.notify("zulip: queued message to " .. it.name .. " not sent: " .. (it.err or "failed"), vim.log.levels.ERROR)
        step(6, it.id)
    end
end

local function recover()
    if stopped then return end
    local ok, err = pcall(store.restore, function(rec) step(8, rec) end)
    if not ok then vim.notify_once(tostring(err), vim.log.levels.ERROR) end
end

function M.recover_legacy()
    local replies = store.legacy(false)
    if #replies == 0 then return vim.notify("zulip: no old replies with text") end
    vim.ui.select(replies, {
        prompt = "Old replies — verify account and delivery before sending",
        format_item = function(r) return r.name .. "  " .. r.text:gsub("\n", " ") end,
    }, function(r)
        if not r then return end
        local target = draft_target(params_of(r.key, r.text), "old reply " .. r.name)
        require("zulip.conversation").compose(target, vim.split(r.text, "\n"), false, true)
    end)
end

local function ensure()
    if poll then return end
    poll = vim.uv.new_timer()
    poll:start(2000, 2000, vim.schedule_wrap(recover))
    local ok, err = pcall(store.legacy, true)
    if not ok then vim.notify(tostring(err), vim.log.levels.WARN) end
    recover()
end

--- Queues `it` (`{ id, params, name, on_state(it, name) }`); `guard`: refuse the same text to the same thread within 120 s.
--- States: sending, queued, sent, failed (`it.fatal`: the server refused it for good; `M.cancel` forgets it), cancelled, duplicate, refused-duplicate.
function M.submit(it, guard)
    ensure()
    items[it.id] = it
    return step(0, table.concat({ it.id, M.key_of(it.params), it.params.content }, US), guard and 2 or 0, 1)
end
function M.cancel(id) step(6, id) end
function M.retry(id) step(5, id) end
--- The server answered: what waited for the connection goes out.
function M.online() ensure() step(7, "") end
function M.count()
    ensure()
    return handle and core.lib().snd_waiting(handle) or 0
end
--- Stop the timer (a reload); the next start takes the records from the file again.
function M.shutdown()
    stopped = true
    if poll then poll:close() end
    store.shutdown()
    for _, it in pairs(items) do
        if it.check_timer and not it.check_timer:is_closing() then it.check_timer:close() end
    end
    if timer then timer:stop() timer:close() timer = nil end
end

return M

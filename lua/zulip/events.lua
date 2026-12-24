--- Event queues, by default one for the sidebar while it is visible; each reconnects after request failures.
--- Every decision (register, poll, back off, re-register a lost queue) is made by the voice core's Verus-checked `conn` state machine (`zulip.core`); this file does the requests.
local api = require("zulip.api")
local config = require("zulip.config")
local M = {}
local sessions = {}
-- Every event ends a poll, so a busy minute spent the 60 calls a minute on polls and a thread opened then stayed empty for up to a minute (playtest 2026-12-23). After `free` polls
-- that brought events within a minute, the next one starts `gap_ms` after the last: what happened in between comes with it.
local PACE = { main = { free = 12, gap_ms = 4000 }, voice = { free = 10, gap_ms = 4000 }, notify = { free = 2, gap_ms = 20000 } }

--- How long the next poll of `session` waits, at `now`.
local function pace(session, name, now)
    local p, busy = PACE[name] or PACE.main, session.busy
    while busy[1] and now - busy[1] > 60000 do table.remove(busy, 1) end
    return #busy < p.free and 0 or math.max(0, busy[#busy] + p.gap_ms - now)
end

local function release(queue_id)
    if queue_id then
        api.request("DELETE", "/events", { queue_id = queue_id }, function() end)
    end
end

--- Cancel the outstanding poll and retry timer of the queue `name` (default `main`); its callbacks become inert.
function M.stop(name)
    name = name or "main"
    local session = sessions[name]
    sessions[name] = nil
    if not session then
        return
    end
    for _, timer in ipairs({ session.timer, session.tick }) do
        timer:stop()
        timer:close()
    end
    if session.poll then
        session.poll:kill(15)
    end
    release(session.queue_id)
end

--- Whether the queue `name` (default `main`) is running.
function M.active(name)
    return sessions[name or "main"] ~= nil
end

--- Cancel every queue.
function M.stop_all()
    for _, name in ipairs(vim.tbl_keys(sessions)) do
        M.stop(name)
    end
end

-- 🧑 "Can it be push-based"
--- Register before refreshing so messages arriving during the snapshot remain queued.
--- `opts` optionally has `name`, `event_types`, `narrow` and `on_error(err)` of the queue; `on_change(events)` gets the
--- non-heartbeat events, and nothing after (re)registration, which is when a snapshot should be refreshed.
function M.start(on_change, opts)
    opts = opts or {}
    local name = opts.name or "main"
    M.stop(name)
    local core = require("zulip.core")
    local loaded, lib = pcall(core.lib)
    if not loaded then
        if opts.on_error then
            opts.on_error(lib)
        end
        return vim.notify(lib, vim.log.levels.ERROR)
    end
    local session = { conn = lib.conn_new(), busy = {}, timer = vim.uv.new_timer(), tick = vim.uv.new_timer() }
    sessions[name] = session
    local function alive()
        return sessions[name] == session
    end
    -- The connection to Zulip, told to the voice core (tag 28), which says "Connection lost." once and "Reconnected." (DESIGN.md "Redesign: one owner per state").
    -- Its source is the `main` event queue (the one the sidebar keeps open for as long as the plugin runs), not `voice.offline`, which is about the voice service:
    -- the first failed request is "retrying", a second failure in a row "offline", a request that answers "live". Only changes are sent.
    local fails = 0
    local function conn(ok)
        if name ~= "main" then return end
        fails = ok and 0 or fails + 1
        local s = ok and 0 or (fails >= 2 and 2 or 1)
        if M.conn_state ~= s then
            M.conn_state = s
            require("zulip.voice").log("events: connection to Zulip %s", ({ [0] = "live", "retrying", "offline" })[s])
            local was = M.conn_was_down
            M.conn_was_down = s ~= 0
            if s ~= 0 and not was then pcall(function() require("zulip.player").connection_lost() end) end
            pcall(function() require("zulip.handsfree").conn(s) end)
            if s == 0 and was then pcall(function() require("zulip.player").reconnected() end) end   -- the core decides what the reconnect resumes
        end
    end
    local function warn(err)
        conn(false)
        if opts.on_error then
            opts.on_error(err)
        end
        if not session.warned then
            session.warned = true
            vim.notify("zulip: " .. err .. "; reconnecting", vim.log.levels.WARN)
        end
    end
    local feed
    local function register()
        api.connect(config.zuliprc, function(err)
            if not alive() then
                return
            end
            if err then
                warn(err)
                return feed(2, 0 / 0)
            end
            api.request("POST", "/register", {
                event_types = opts.event_types or { "message", "update_message_flags", "delete_message", "update_message" },
                narrow = opts.narrow,
                fetch_event_types = {},
                apply_markdown = false,
            }, function(register_err, reply)
                if not alive() then
                    return release(reply and reply.queue_id)
                end
                if register_err then
                    warn(register_err)
                    return feed(2, 0 / 0)
                end
                conn(true)
                session.queue_id = reply.queue_id
                session.timeout_seconds = (reply.event_queue_longpoll_timeout_seconds or 90) + 10
                feed(2, reply.last_event_id)
            end)
        end)
    end
    local function poll(last_event_id, dont_block)
        local polled_at = core.now()
        session.poll = api.request("GET", "/events", {
            queue_id = session.queue_id,
            last_event_id = last_event_id,
            dont_block = dont_block,
        }, function(err, reply, _, code)
            if not alive() then
                return
            end
            session.poll = nil
            if session.aborting then
                session.aborting = false
                return feed(4)
            end
            if err then
                if code == "BAD_EVENT_QUEUE_ID" then
                    return feed(5)
                end
                if code == "RATE_LIMIT_HIT" then
                    return feed(6, core.now() + 10000)
                end
                warn(err)
                return feed(7)
            end
            session.warned = false
            conn(true)
            local changed, max_id = {}, 0 / 0
            for _, event in ipairs(reply.events) do
                if event.id > last_event_id then
                    max_id = max_id == max_id and math.max(max_id, event.id) or event.id
                    if event.type ~= "heartbeat" then
                        changed[#changed + 1] = event
                    end
                end
            end
            if #changed > 0 then
                session.busy[#session.busy + 1] = polled_at
                local kinds = {}
                for _, event in ipairs(changed) do
                    kinds[event.type] = (kinds[event.type] or 0) + 1
                end
                local parts = {}
                for kind, n in pairs(kinds) do
                    parts[#parts + 1] = kind .. "=" .. n
                end
                table.sort(parts)
                require("zulip.voice").log("events[%s]: %d arrived (%s), poll took %d ms", name, #changed, table.concat(parts, " "), core.now() - polled_at)
                M.arrived_at = core.now()
                on_change(changed)
            end
            feed(3, max_id)
        end, session.timeout_seconds)
    end
    --- Feeds one event (tags in `src/ffi.rs`, `conn_step`) and performs the action the core returns.
    feed = function(tag, a)
        if not alive() then
            return
        end
        local action = lib.conn_step(session.conn, tag, a or 0, core.now())
        if action == 1 then
            register()
        elseif action == 2 then
            local after, dont_block, wait_ms = lib.out_a(), lib.out_b() == 1, pace(session, name, core.now())
            if wait_ms > 0 then
                vim.defer_fn(function() if alive() then poll(after, dont_block) end end, wait_ms)
            else
                poll(after, dont_block)
            end
        elseif action == 3 and session.poll then -- a stalled poll: its answer comes back as aborted
            session.aborting = true
            session.poll:kill(15)
        elseif action == 4 then -- a new queue: refresh the snapshot, then poll
            on_change()
            return feed(0)
        end
        local wait_until = lib.conn_wait_until(session.conn)
        if alive() and wait_until == wait_until then
            session.timer:start(math.max(0, wait_until - core.now()), 0, vim.schedule_wrap(function()
                feed(0)
            end))
        end
    end
    session.tick:start(3000, 3000, vim.schedule_wrap(function() -- lets the core notice a stalled poll
        feed(0)
    end))
    feed(0)
end

return M

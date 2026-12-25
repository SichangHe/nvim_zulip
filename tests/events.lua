--- Exercise the real curl transport against a local HTTP event server; sends nothing to Zulip.
--- Run with `nvim -l tests/events.lua`; only failures are printed.
vim.env.XDG_STATE_HOME = vim.fn.tempname() -- settings saved by the tests stay out of the real state
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api, sidebar = require("zulip.api"), require("zulip.sidebar")
sidebar.full_refresh_ms = 0   -- these events carry no whole message, so each needs a full refresh; the debounce has its own test
local config = require("zulip.config")
config.refresh_ms, config.mark_read = 20, false
require("zulip.config").voice.autoplay = false
local failures = 0
local notices = {}
vim.notify = function(message) notices[#notices + 1] = message end
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print("FAIL " .. name .. ": " .. vim.inspect(got) .. " ~= " .. vim.inspect(want))
    end
end
local function await(name, predicate)
    check(name, vim.wait(3000, predicate, 5), true)
end
local server = vim.uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
local peers, polls, registrations, snapshots, deleted = {}, {}, 0, 0, 0
local event_id, newest, read = 0, 1, false
local held_snapshot, hold_snapshot, held_register, hold_register
local fail_conversation = false
local sub_calls = 0
local function respond(peer, reply)
    if peer:is_closing() then
        return
    end
    local body = vim.json.encode(reply)
    peer:write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body, function()
        if not peer:is_closing() then
            peer:close()
        end
    end)
end
local function messages()
    local result = {}
    for id = 1, newest do
        result[#result + 1] = {
            id = id, type = "stream", stream_id = 7, subject = "topic", display_recipient = "channel",
            sender_full_name = "Sender", timestamp = 0, content = "message " .. id,
            flags = read and { "read" } or {},
        }
    end
    return { result = "success", messages = result }
end
local function route(peer, method, path)
    if path == "/api/v1/register" then
        registrations = registrations + 1
        local reply = { result = "success", queue_id = "queue" .. registrations, last_event_id = event_id, event_queue_longpoll_timeout_seconds = 60 }
        if hold_register then
            held_register = function() respond(peer, reply) end
        else
            respond(peer, reply)
        end
    elseif path:match("^/api/v1/events") and method == "GET" then
        check("acknowledge received events", tonumber(path:match("last_event_id=(%d+)")), event_id)
        polls[#polls + 1] = peer
    elseif path == "/api/v1/events" and method == "DELETE" then
        deleted = deleted + 1
        respond(peer, { result = "success" })
    elseif path:match("^/api/v1/get_stream_id") then
        respond(peer, { result = "error", msg = "no voice channel here" }) -- the voice module stays offline: no second queue
    elseif path == "/api/v1/users/me/subscriptions" then
        sub_calls = sub_calls + 1
        respond(peer, { result = "success", subscriptions = {} })
    elseif path:match("^/api/v1/messages") then
        if path:find("anchor=%d") then return respond(peer, messages()) end   -- the time of one message (which conversations are old), not a snapshot
        snapshots = snapshots + 1
        if fail_conversation and path:find("narrow=", 1, true) then
            fail_conversation = false
            return respond(peer, { result = "error", msg = "temporary conversation failure" })
        end
        local reply = messages()
        if hold_snapshot then
            held_snapshot = function() respond(peer, reply) end
        else
            respond(peer, reply)
        end
    else
        error("unexpected request: " .. method .. " " .. path)
    end
end
assert(server:listen(32, function(err)
    assert(not err, err)
    local peer = vim.uv.new_tcp()
    assert(server:accept(peer))
    peers[#peers + 1] = peer
    local received = ""
    peer:read_start(vim.schedule_wrap(function(read_err, data)
        assert(not read_err, read_err)
        if not data then
            if not peer:is_closing() then peer:close() end
            return
        end
        received = received .. data
        local boundary = received:find("\r\n\r\n", 1, true)
        local length = tonumber(received:lower():match("content%-length: (%d+)")) or 0
        if boundary and #received >= boundary + 3 + length then
            peer:read_stop()
            local method, path = received:match("^(%u+) (%S+)")
            route(peer, method, path)
        end
    end))
end))
api.account = { email = "test", key = "test", user_id = 1, site = "http://127.0.0.1:" .. server:getsockname().port }
local function event(kind, message, extra)
    event_id = event_id + 1
    local peer = table.remove(polls, 1)
    assert(peer, "no pending poll")
    respond(peer, { result = "success", events = { vim.tbl_extend("force", { id = event_id, type = kind, message = message }, extra or {}) } })
    await("next long poll", function() return #polls > 0 end)
end
sidebar.toggle()
await("registered snapshot", function() return #sidebar.rows == 1 and #polls == 1 end)
check("register once", registrations, 1)
local idle_snapshots = snapshots
event("heartbeat")
check("heartbeat does not fetch messages", snapshots, idle_snapshots)
do -- the subscriptions are fetched once, not per refresh; the log shows arrival and application
    local calls = sub_calls
    for _ = 1, 2 do
        local snaps = snapshots
        event("message")
        await("refresh after event", function() return snapshots > snaps end)
        sidebar.refresh()
    end
    check("subscriptions not refetched per refresh", sub_calls, calls)
    local log = table.concat(require("zulip.voice").log_lines(), "\n")
    check("log: event arrival", log:find("events[main]: 1 arrived (message=1), poll took", 1, true) ~= nil, true)
    check("log: sidebar applied", log:find("sidebar: refreshed 1 conversations in", 1, true) ~= nil, true)
end
require("zulip.conversation").open(sidebar.rows[1])
local conversation = require("zulip.conversation")
local buf = conversation.bufs["7/topic"]
await("conversation loads", function() return vim.b[buf].zulip_newest_id == 1 end)
local win = vim.fn.bufwinid(buf)
vim.api.nvim_win_set_cursor(win, { 3, 0 })
local cursor = vim.api.nvim_win_get_cursor(win)
newest = 2
event("message")
await("message reaches conversation", function() return vim.b[buf].zulip_newest_id == 2 end)
check("cursor preserved", vim.api.nvim_win_get_cursor(win), cursor)
-- the refresh the message event above started must be over before the flags change: one that was requested while the messages were still
-- unread would otherwise land after the flags event and put the unread count back
await("sidebar refresh settled", function() return not sidebar.refreshing and not sidebar.pending end)
read = true
event("update_message_flags", nil, { flag = "read", op = "add", messages = { 1, 2 } })
await("read flags update sidebar", function() return sidebar.rows[1].n_unread == 0 end)
hold_snapshot = true
sidebar.refresh()
await("snapshot held", function() return held_snapshot ~= nil end)
newest = 3
event("message")
hold_snapshot = false
held_snapshot()
await("event during snapshot is not lost", function() return sidebar.rows[1].newest_id == 3 end)
respond(table.remove(polls, 1), { result = "error", code = "BAD_EVENT_QUEUE_ID", msg = "expired queue" })
newest = 4
await("reconnect refreshes missed messages", function() return registrations == 2 and sidebar.rows[1].newest_id == 4 and #polls == 1 end)
check("an expired queue is replaced silently", notices, {})
await("conversation catches up after reconnect", function() return vim.b[buf].zulip_newest_id == 4 end)
fail_conversation, newest = true, 5
event("message")
await("failed conversation refresh retries without another event", function() return vim.b[buf].zulip_newest_id == 5 end)
check("conversation failure reported", notices[1], "zulip: temporary conversation failure")
local deleted_before_hide = deleted
sidebar.toggle()
-- the open conversation keeps its live updates with the sidebar hidden
check("queue kept on hide while a conversation is open", deleted, deleted_before_hide)
await("queue still polling", function() return #polls > 0 end)
newest = 6
event("message", { type = "stream", stream_id = 7, subject = "Topic" })
await("hidden sidebar: open conversation updates", function() return vim.b[buf].zulip_newest_id == 6 end)
-- the conversation sits in the only window left: show another buffer there (closing the last window is impossible, and a conversation
-- still in a window keeps the queue, so the hides below would release nothing and pass or fail only by the timing of unrelated DELETEs)
for _, w in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_win_call(w, function() vim.cmd("enew") end)
end
check("no conversation in a window", sidebar.conversation_open(), false)
polls = {}
sidebar.toggle() -- shown again (its restart releases the queue kept for the conversation), then hidden with no conversation in a window: the queue is released
await("restart released the kept queue", function() return deleted == deleted_before_hide + 1 end)
await("shown again: polling", function() return #polls > 0 end)
local deleted_shown = deleted
sidebar.toggle()
await("queue released on hide", function() return deleted > deleted_shown end)
polls = {}
hold_register = true
sidebar.toggle()
await("registration held", function() return held_register ~= nil end)
sidebar.toggle()
local before_deleted, before_snapshots = deleted, snapshots
held_register()
await("late registration released", function() return deleted > before_deleted end)
check("late registration does not refresh", snapshots, before_snapshots)
for _, peer in ipairs(peers) do
    if not peer:is_closing() then peer:close() end
end
server:close()
os.exit(failures == 0 and 0 or 1)

--- Sending never waits, headless: `nvim --headless -u NONE -l tests/send_fast.lua`.
--- With the sidebar's refresh in flight (and a queue behind it): Enter returns control within 50 ms, the compose box is gone and the text shows as "sending…"
--- at once, the POST goes out urgent within 100 ms, and the outcome only changes the mark. The sidebar updates from an event without any fetch.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv, voice, player, sidebar = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player"), require("zulip.sidebar")
config.voice.autoplay = false
sidebar.start_events = function() end
vim.notify = function() end
voice.earcon = function() end
player.read = function() end
api.account = { user_id = 1, site = "https://x.y" }
local posts, gets, held = {}, 0, {}
api.request = function(method, path, params, cb, _, urgent)
    if method == "POST" and path == "/messages" then
        posts[#posts + 1] = { at = vim.uv.hrtime(), urgent = urgent, content = params.content }
        local job = { kill = function() end }
        job.started_at = vim.uv.now()
        vim.defer_fn(function() cb(nil, { id = 7 }) end, 30)
        return job
    elseif method == "GET" and path == "/messages" and params.anchor == "newest" then
        gets = gets + 1
        vim.schedule(function() cb(nil, { messages = { { id = 5, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "old", flags = { "read" } } } }) end)
    elseif method == "GET" and path == "/messages" then
        held[#held + 1] = cb   -- anything else (a sidebar refresh) hangs in the queue
    else cb(nil, {}) end
    return { kill = function() end }
end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local A = { key = "1/t", name = "c > 1", stream_id = 1, topic = "t", newest_id = 5, n_unread = 0 }
conv.convs[A.key] = A
conv.open(A) vim.wait(200, function() return conv.shown[conv.bufs[A.key]] end, 2)
local function text() return table.concat(vim.api.nvim_buf_get_lines(conv.bufs[A.key], 0, -1, false), "\n") end
-- a sidebar refresh is in flight
held = {}
api.request("GET", "/messages", { anchor = "newest_unread_sidebar_stub" }, function() end)
conv.compose(A)
local compose = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(compose, 0, -1, false, { "hello there" })
local t0 = vim.uv.hrtime()
vim.cmd("write")
local back = (vim.uv.hrtime() - t0) / 1e6
ck("Enter returns within 50 ms", back < 50, back)
ck("the text shows as sending at once", text():find("sending", 1, true) and text():find("hello there", 1, true), text())
vim.wait(100, function() return #posts > 0 end, 1)
local post_ms = posts[1] and (posts[1].at - t0) / 1e6 or math.huge
ck("POST within 100 ms of Enter", post_ms < 100, post_ms)
ck("POST is urgent", posts[1] and posts[1].urgent == true)
vim.wait(100)
ck("compose box is gone", not vim.api.nvim_buf_is_valid(compose))
vim.wait(300, function() return not text():find("sending", 1, true) end, 5)
ck("the mark goes once it is sent", not text():find("sending", 1, true), text())
-- the sidebar: an event updates the row with no fetch, and a flood of unreadable events makes at most one refresh per debounce
sidebar.rows = { { key = "1/t", name = "c > 1", stream_id = 1, channel = "c", topic = "t", newest_id = 5, n_unread = 0 } }
sidebar.buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_open_win(sidebar.buf, false, { relative = "editor", row = 0, col = 0, width = 20, height = 5 })
local before = gets
held = {}
local ok = sidebar.apply_event({ type = "message", flags = {}, message = { id = 9, type = "stream", stream_id = 1, subject = "t", display_recipient = "c", sender_id = 2, sender_full_name = "P", timestamp = 0, content = "x" } })
ck("event applied to the row", ok and sidebar.rows[1].newest_id == 9 and sidebar.rows[1].n_unread == 1, vim.inspect(sidebar.rows))
ck("no fetch for it", gets == before and #held == 0, gets)
local refreshes = 0
sidebar.refresh = function() refreshes = refreshes + 1 end
sidebar.last_full = vim.uv.now()
sidebar.full_refresh_ms = 400
for _ = 1, 10 do sidebar.schedule_refresh() end
vim.wait(150)
ck("debounced: none yet", refreshes == 0, refreshes)
vim.wait(1000, function() return refreshes > 0 end, 10)
vim.wait(200)
ck("debounced: exactly one", refreshes == 1, refreshes)
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("send fast ok")
vim.cmd("qa!")

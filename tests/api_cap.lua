--- The call cap, headless, with a stubbed curl: `nvim --headless -u NONE -l tests/api_cap.lua`.
--- Background calls leave half the cap free; urgent and normal calls never wait behind them; mark-read of a scroll through a thread is one call;
--- a switch that waits shows "loading…" and starts the loading sound; calls are counted by path.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local bin = vim.fn.tempname()
vim.fn.mkdir(bin, "p")
local msgs = {}
for i = 1, 30 do msgs[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "m " .. i, flags = {}, type = "stream", stream_id = 1, subject = "t" } end
vim.fn.writefile({ vim.json.encode({ result = "success", messages = msgs, subscriptions = {}, queue_id = "q", last_event_id = 0, events = {} }) }, bin .. "/reply.json")
vim.fn.writefile({ "#!/bin/sh", "cat >/dev/null", 'sleep "${FAKE_DELAY:-0}"', "cat " .. bin .. "/reply.json" }, bin .. "/curl")
vim.fn.system({ "chmod", "+x", bin .. "/curl" })
vim.env.PATH = bin .. ":" .. vim.env.PATH
vim.env.FAKE_DELAY = "0"
local config = require("zulip.config")
local api, conv, voice, player = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player")
api.no_count_log = true
api.account = { user_id = 1, email = "a@b", key = "k", site = "https://x.y" }
config.voice.autoplay = false
config.mark_read = true
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
voice.earcon, voice.play_earcon = function() end, function() end
player.read = function() end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end

-- 2. a switch: cached messages at once; "loading…" and the loading sound while the fetch waits
local sounds, stopped = 0, 0
voice.loading_sound = function() sounds = sounds + 1; return function() stopped = stopped + 1 end end
local A = { key = "1/t", name = "c > t", stream_id = 1, topic = "t", newest_id = 30, n_unread = 30 }
conv.convs[A.key] = A
vim.env.FAKE_DELAY = "0.6"
conv.open(A)
local buf = conv.bufs[A.key]
ck("placeholder while loading", vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "loading…", vim.inspect(vim.api.nvim_buf_get_lines(buf, 0, 2, false)))
vim.wait(400, function() return sounds > 0 end, 10)
ck("loading sound after the threshold", sounds == 1, sounds)
vim.wait(3000, function() return conv.shown[buf] end, 10)
vim.wait(100, function() return false end, 10)
ck("rendered", conv.shown[buf] ~= nil)
ck("sound stopped", stopped == 1, stopped)
ck("placeholder gone", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "loading…")

-- 3. a second switch to the cached thread, cache current: no fetch, no indicator
vim.env.FAKE_DELAY = "0"
conv.shown[buf].unread = conv.shown[buf].unread
A.n_unread = 0
local before = api.counts.total
conv.open(A)
vim.wait(200, function() return false end, 10)
ck("cached switch fetches nothing", api.counts.total == before, api.counts.total - before)

-- 4. scrolling through the thread, a row at a time: one mark-read call
conv.READ_BATCH_MS = 150
local shown = conv.shown[buf]
for _, m in ipairs(shown.messages) do shown.unread[m.id] = true end
local win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(win, buf)
local last = vim.api.nvim_buf_line_count(buf)
before = api.counts.by_path["POST /messages/flags (bg)"] or 0
for row = 1, last do
    vim.api.nvim_win_set_cursor(win, { row, 0 })
    conv.mark_seen(buf, win)
end
vim.wait(1500, function() return (api.counts.by_path["POST /messages/flags (bg)"] or 0) > before end, 10)
vim.wait(300, function() return false end, 10)
ck("mark-read is one call", (api.counts.by_path["POST /messages/flags (bg)"] or 0) - before == 1, (api.counts.by_path["POST /messages/flags (bg)"] or 0) - before)
-- 5. 40 background calls: about half the cap starts now; an urgent and a normal call start at once
local started = 0
for _ = 1, 40 do api.request("GET", "/users/me/subscriptions", {}, function() end, nil, "background") end
vim.wait(300, function() return false end, 20)
local bg = 0
for k, n in pairs(api.counts.by_path) do if k:find("(bg)", 1, true) then bg = bg + n end end
ck("background capped at half", bg <= 30 and bg > 20, bg)
local t0, urgent_ms, normal_ms = vim.uv.now(), nil, nil
api.request("POST", "/messages", { content = "x" }, function() urgent_ms = vim.uv.now() - t0 end, nil, true)
api.request("GET", "/events", {}, function() normal_ms = vim.uv.now() - t0 end)
vim.wait(1000, function() return urgent_ms and normal_ms end, 10)
ck("urgent not behind background", urgent_ms and urgent_ms < 500, urgent_ms)
ck("normal not behind background", normal_ms and normal_ms < 500, normal_ms)
ck("counted by path", api.counts.by_path["POST /messages"] == 1 and api.counts.by_path["GET /users/me/subscriptions (bg)"] > 20, vim.inspect(api.counts.by_path))

print(fails == 0 and "ok api_cap" or ("FAILED " .. fails))
os.exit(fails == 0 and 0 or 1)

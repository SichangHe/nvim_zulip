--- Render speed, headless: `nvim --headless -u NONE -l tests/render_speed.lua`.
--- Switching to a big real thread (100 shown messages of long Markdown, code blocks, tables, unread) must render fast and never block the main loop.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local BUDGET_MS = tonumber(vim.env.RENDER_BUDGET_MS) or 1000 -- generous for CI; a real run takes tens of ms
local config = require("zulip.config")
local api, conv, voice, player = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player")
config.voice.autoplay = true
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
api.account = { user_id = 1, site = "https://x.y" }
voice.earcon, voice.play_earcon = function() end, function() end
local N = tonumber(vim.env.RENDER_N) or config.n_shown
local body = {}
for i = 1, 30 do
    body[#body + 1] = ("Paragraph %d with **bold**, `code`, a [link](/user_uploads/a/b/f%d.png) and long words to make the line long enough to wrap. "):format(i, i):rep(3)
    if i % 5 == 0 then body[#body + 1] = "```lua\nlocal x = 1\nprint(x)\n```" end
    if i % 7 == 0 then body[#body + 1] = "| a | b |\n|---|---|\n| 1 | 2 |" end
    if i % 3 == 0 then body[#body + 1] = "- item\n- item two" end
end
local text = table.concat(body, "\n\n")
local msgs = {}
for i = 1, N do msgs[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = text .. i, flags = {} } end
-- The production stall: a long digit run made the speech cleaning quadratic (~11 s per 30 KB message).
msgs[N].content = ("1234567890"):rep(3000) .. " k 5-6 and 7M " .. ("0123456789 "):rep(500)
local reply = msgs
api.request = function(method, path, params, cb)
    if path == "/messages" and method == "GET" then
        cb(nil, { messages = vim.deepcopy(reply) })
    else cb(nil, { events = {} }) end
end
local c = { key = "1/t", name = "c > 1", stream_id = 1, topic = "t" }
local t0 = vim.uv.hrtime()
conv.open(c)
vim.wait(20000, function() return conv.shown[conv.bufs[c.key]] end, 1)
local ms = (vim.uv.hrtime() - t0) / 1e6
local buf = conv.bufs[c.key]
print(("opened %d messages, %d lines: %.0f ms (budget %d)"):format(N, vim.api.nvim_buf_line_count(buf), ms, BUDGET_MS))
if ms > BUDGET_MS then print("FAIL: too slow") vim.cmd("cquit 1") end
print("ok")
vim.cmd("qa!")

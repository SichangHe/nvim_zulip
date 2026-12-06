--- Cache kept by events, headless: `nvim --headless -u NONE -l tests/cache_events.lua`.
--- A message event goes into its conversation's cache at once, so opening the thread renders it with no fetch (within 100 ms);
--- when the cache is behind (newer message known to the sidebar) only the newer messages are fetched, ahead of other queued calls.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv, voice, player = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player")
config.voice.autoplay = false
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
voice.earcon, voice.play_earcon = function() end, function() end
player.read = function() end
api.account = { user_id = 1, site = "https://x.y" }
local fetches = {}
local function msgs(n)
    local t = {}
    for i = 1, n do t[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "old " .. i, flags = { "read" } } end
    return t
end
api.request = function(method, path, params, cb, _, urgent)
    if path == "/messages" and method == "GET" then
        fetches[#fetches + 1] = { params = params, urgent = urgent }
        if params.anchor == "newest" then
            vim.schedule(function() cb(nil, { messages = msgs(5) }) end)
        else
            vim.schedule(function()
                cb(nil, { messages = { { id = 6, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "fetched six", flags = {} } } })
            end)
        end
    else cb(nil, {}) end
end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local A = { key = "1/t", name = "c > 1", stream_id = 1, topic = "t", newest_id = 5, n_unread = 0 }
local B = { key = "2/t", name = "c > 2", stream_id = 2, topic = "t", newest_id = 5, n_unread = 0 }
conv.convs[A.key], conv.convs[B.key] = A, B
conv.open(A) vim.wait(200, function() return conv.shown[conv.bufs[A.key]] end, 2)
conv.open(B) vim.wait(200, function() return conv.shown[conv.bufs[B.key]] end, 2)
local function text(c) return table.concat(vim.api.nvim_buf_get_lines(conv.bufs[c.key], 0, -1, false), "\n") end
-- event while A is in the background, then open A
local event = { type = "message", flags = {}, message = { id = 6, type = "stream", stream_id = 1, subject = "t", sender_id = 2, sender_full_name = "P", timestamp = 0, content = "brand new six" } }
ck("event merged", conv.on_message(event) == true)
vim.wait(20)
fetches = {}
local t0 = vim.uv.hrtime()
conv.open(A)
ck("rendered at once on open", text(A):find("brand new six", 1, true), text(A))
local took = (vim.uv.hrtime() - t0) / 1e6
ck("within 100 ms", took < 100, took)
vim.wait(150)
ck("no fetch", #fetches == 0, vim.inspect(fetches))
ck("shown as unread", conv.shown[conv.bufs[A.key]].unread[6], "unread flag")
-- cache behind: the sidebar knows message 6, nothing arrived as an event
B.newest_id, B.n_unread = 6, 1
fetches = {}
conv.open(A)
conv.open(B)
vim.wait(300, function() return text(B):find("fetched six", 1, true) end, 2)
ck("one fetch, only newer, urgent", #fetches == 1 and fetches[1].params.anchor == 5 and fetches[1].params.include_anchor == false and fetches[1].urgent, vim.inspect(fetches))
ck("newer message rendered", text(B):find("fetched six", 1, true), text(B))
ck("older messages kept", text(B):find("old 1", 1, true), text(B))
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("cache events ok")
vim.cmd("qa!")

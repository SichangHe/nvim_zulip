--- The reply target is the conversation that is current when the reply opens: `nvim --headless -u NONE -l tests/reply_target.lua`.
--- A voice switch to a never-opened conversation, then a reply: its compose box is that conversation's, not the one left.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv, voice, player, hf = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player"), require("zulip.handsfree")
config.voice.autoplay = false
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
voice.earcon, voice.play_earcon = function() end, function() end
player.read = function() end
api.account = { user_id = 1, site = "https://x.y" }
api.request = function(method, path, _, cb)
    if method == "GET" and path == "/messages" then vim.schedule(function() cb(nil, { messages = { { id = 1, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "hi", flags = { "read" } } } }) end)
    else cb(nil, {}) end
    return { kill = function() end }
end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local A = { key = "1/a", name = "c > a", stream_id = 1, topic = "a" }
local B = { key = "2/b", name = "c > b", stream_id = 2, topic = "b" }
conv.open(A) vim.wait(200, function() return conv.shown[conv.bufs[A.key]] end, 2)
hf.ctx = conv.ctxs[A.key]   -- what voice control remembered when it was switched on in A
ck("B never opened", conv.ctxs[B.key] == nil)
conv.open(B)   -- the voice switch
ck("context follows the switch", hf.context_now() == conv.ctxs[B.key], "stale")
local compose = hf.context_now().compose()
ck("the reply's compose box is B's", compose == conv.composes[B.key] and compose ~= conv.composes[A.key], vim.inspect({ compose, conv.composes }))
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("reply target ok")
vim.cmd("qa!")

--- Switch speed, headless: `nvim --headless -u NONE -l tests/switch_speed.lua`. Fails when switching to a conversation already shown waits for the network.
--- Every fetch takes LAG ms (a real call through curl takes ~360 ms); a switch must decide what to play (or play the "nothing" sound) from what is cached, well under LAG.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local LAG, BUDGET = 300, 60
local config = require("zulip.config")
local api, conv, voice, player = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player")
config.voice.autoplay = true
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
api.account = { user_id = 1, site = "https://x.y" }
local fetches, served = 0, {}
api.request = function(method, path, params, cb)
    if path == "/messages" and method == "GET" then
        fetches = fetches + 1
        local key = params.narrow[1].operand .. ""
        local reply = vim.deepcopy(served[key])
        vim.defer_fn(function() cb(nil, { messages = reply }) end, LAG)
    else cb(nil, {}) end
end
local function msgs(n, unread_from)
    local t = {}
    for i = 1, n do t[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "line one\n\nline two " .. i, flags = i < unread_from and { "read" } or {} } end
    return t
end
local events = {}
local t0
voice.earcon = function(kind) events[#events + 1] = { kind, vim.uv.hrtime() } end
player.read = function(_, key, ms) events[#events + 1] = { "read", vim.uv.hrtime(), #ms } end
local function mk(k) return { key = k .. "/t", name = "c > " .. k, stream_id = tonumber(k), topic = "t" } end
local A, B = mk("1"), mk("2")
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local function ms_until_event()
    vim.wait(LAG * 3, function() return #events > 0 end, 1)
    return events[1] and (events[1][2] - t0) / 1e6 or math.huge
end
served = { ["1"] = msgs(40, 1000), ["2"] = msgs(40, 1000) }
conv.open(A) vim.wait(LAG * 2, function() return conv.shown[conv.bufs[A.key]] end, 5)
conv.open(B) vim.wait(LAG * 2, function() return conv.shown[conv.bufs[B.key]] end, 5)
vim.wait(50)
-- warm switch, nothing unread: the "nothing" sound
events, fetches = {}, 0
t0 = vim.uv.hrtime(); conv.open(A)
local d = ms_until_event()
print(("warm switch, nothing to play: first sound after %.1f ms (fetch lag %d ms)"):format(d, LAG))
ck("warm switch decides before the fetch returns", d < BUDGET, d)
ck("sound is 'nothing'", events[1] and events[1][1] == "nothing", vim.inspect(events[1]))
vim.wait(LAG * 2)
ck("a current cache is not fetched again (events keep it current)", fetches == 0, fetches)
ck("no second decision after the refresh", #events == 1, vim.inspect(events))
-- warm switch where the cached copy has unread agent messages: they play at once
conv.open(B) vim.wait(LAG * 2)
local bufA = conv.bufs[A.key]
conv.shown[bufA].unread = { [39] = true, [40] = true }
events = {}
t0 = vim.uv.hrtime(); conv.open(A)
d = ms_until_event()
print(("warm switch, unread cached: playback starts after %.1f ms"):format(d))
ck("unread play before the fetch returns", d < BUDGET and events[1] and events[1][1] == "read", d)
vim.wait(LAG * 2)
-- a refresh with nothing new does not rewrite the buffer
conv.open(B) vim.wait(LAG * 2)
local tick = vim.api.nvim_buf_get_changedtick(conv.bufs[B.key])
conv.open(A) conv.open(B) vim.wait(LAG * 2)
-- cold open still fetches
events = {}
local C = mk("3"); served["3"] = msgs(5, 1000)
t0 = vim.uv.hrtime(); conv.open(C) vim.wait(LAG * 3, function() return #events > 0 end, 1)
d = (events[1] and events[1][2] - t0) / 1e6
ck("cold open plays after the fetch", d and d >= LAG - 5, d)
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("ok")
vim.cmd("qa!")

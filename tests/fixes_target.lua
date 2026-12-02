vim.g.zulip_handsfree_legacy = true   -- drives the old implementation (see tests/core_voice.lua for the core shell)
--- Replay of the client log 22:07:05-22:07:20 (2026-12-02): `nvim --headless -u NONE -l tests/fixes_target.lua`.
--- terminal_viz was reading, command mode held it, "switch back" showed workdir_consolidation, but terminal_viz resumed on "play" and replies went to terminal_viz.
--- One current conversation: display, playback and reply target all follow `conversation.current`, however the switch happened.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv, voice, player, hf = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player"), require("zulip.handsfree")
require("zulip.sidebar").start_events = function() end
config.voice.autoplay = true
vim.notify = function() end
voice.earcon, voice.say = function() end, function() end
api.account = { user_id = 1, site = "https://x.y" }
local queue = {}
api.request = function(method, path, params, cb)
    if path == "/messages" and method == "GET" then
        local t = {}
        for i = 1, 3 do t[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "hello " .. i, flags = { "read" } } end
        queue[#queue + 1] = function() cb(nil, { messages = t }) end
    else cb(nil, {}) end
end
local function flush() while #queue > 0 do table.remove(queue, 1)() end end
player.h = require("zulip.core").lib().play_new()
local fails = 0
local function ck(name, got, want) if not vim.deep_equal(got, want) then fails = fails + 1 print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end end
local function mk(k, topic) return { key = k .. "/t", name = "c > " .. topic, stream_id = tonumber(k), topic = topic } end
local TV, WC = mk("1", "terminal_viz"), mk("2", "workdir_consolidation")
conv.open(TV) flush() conv.open(WC) flush()
local function stale_run(c) return { buf = conv.bufs[c.key], key = c.key, state = "playing", items = {}, i = 1, idx = 0, gen = 0 } end
local function reply_target() local ctx = conv.context() local buf = ctx and ctx.compose() return buf and conv.compose_of[buf] and conv.compose_of[buf].key end
local function check_all(how, want)
    ck(how .. ": current", conv.current.key, want.key)
    ck(how .. ": the reading of the old thread stopped", player.run, nil)
    ck(how .. ": the window shows it", vim.api.nvim_win_get_buf(0), conv.bufs[want.key])
    ck(how .. ": replies go to the thread shown", reply_target(), want.key)
end
hf.on = true
for name, go in pairs({
    ["voice switch back"] = function() hf.switch_back() end,
    ["open"] = function() conv.open(WC) end,
    [":buffer"] = function() vim.cmd("buffer " .. conv.bufs[WC.key]) end,
}) do
    conv.open(WC) flush() conv.open(TV) flush()
    hf.ctx = conv.ctxs[TV.key]   -- as left by voice control being switched on while terminal_viz was open
    player.run = stale_run(TV)
    player.run.held, player.run.holders = true, { voice = true }   -- held by command mode, its chunk killed
    go() flush()
    check_all(name, WC)
    -- "play" after the switch must not bring the old thread back
    player.continue()
    ck(name .. ": play after the switch has nothing of the old thread to resume", player.run, nil)
end
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("ok")
vim.cmd("qa!")

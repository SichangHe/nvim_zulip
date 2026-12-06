vim.g.zulip_handsfree_legacy = true   -- drives the old implementation (see tests/core_voice.lua for the core shell)
--- Replays of the 2026-12-02 client log (nvim parts, 22:03-22:05): `nvim --headless -u NONE -l tests/fixes_switch.lua`. Stubs the Zulip API and the sounds.
--- (1) the command word held playback only once a chunk was "playing", so a chunk still loading started over command mode (log 22:05:09 -> held 22:05:13);
--- (2) after switching away from a reading held by command mode, the new conversation neither played nor said "nothing" (log 22:05:18);
--- (3) in voice control the plugin says "Now on NAME" after a switch with nothing unread, as the web app does, through the audio queue.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv, voice, player, hf = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.player"), require("zulip.handsfree")
require("zulip.sidebar").start_events = function() end
config.voice.autoplay = true
vim.notify = function() end
api.account = { user_id = 1, site = "https://x.y" }
local served, queue = {}, {}
api.request = function(method, path, params, cb)
    if path == "/messages" and method == "GET" then
        local reply = vim.deepcopy(served[params.narrow[1].operand .. ""])
        queue[#queue + 1] = function() cb(nil, { messages = reply }) end
    else cb(nil, {}) end
end
local function flush() while #queue > 0 do table.remove(queue, 1)() end end
local function msgs(n, unread) local t = {} for i = 1, n do t[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "hello " .. i, flags = unread and {} or { "read" } } end return t end
local sounds, said, reads = {}, {}, {}
voice.earcon = function(kind) sounds[#sounds + 1] = kind end
voice.say = function(text) said[#said + 1] = text end
player.read = function(_, key, ms) if not vim.list_contains(reads, key) then reads[#reads + 1] = key end end   -- the real one marks the messages queued, so a refresh does not read them twice
player.h = require("zulip.core").lib().play_new()
local fails = 0
local function ck(name, got, want) if not vim.deep_equal(got, want) then fails = fails + 1 print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end end
local function mk(k, topic) return { key = k .. "/t", name = "c > " .. topic, stream_id = tonumber(k), topic = topic } end
local A, B = mk("1", "terminal_viz"), mk("2", "workdir_consolidation")
served = { ["1"] = msgs(3, false), ["2"] = msgs(3, false) }
hf.on, hf.reply, hf.command_until, hf.choice, hf.done_id, hf.kws_command_at = true, nil, nil, nil, nil, nil
conv.open(A) flush() conv.open(B) flush()

-- (3) a switch in voice control says the target (cached switch, no network wait)
sounds, said = {}, {}
conv.open(A)
ck("announces the agent switched to", said, { "Now on terminal_viz" })
ck("no end-of-queue sound on top of it", sounds, {})
flush()
ck("the refresh does not announce again", said, { "Now on terminal_viz" })
hf.on = false
said = {}
conv.open(B) flush()
ck("outside voice control nothing is said", said, {})
hf.on = true

-- (1) the command word holds a chunk that is still loading
for _, state in ipairs({ "loading", "playing" }) do
    local run = { buf = conv.bufs[A.key], key = A.key, state = state, items = {}, i = 1, idx = 0, gen = 0 }
    player.run = run
    hf.command_until, hf.reply, hf.cmd_held = nil, nil, false
    hf.kws("POTATO", { id = 1 })
    ck("command word holds playback in state " .. state, player.held(), true)
    player.release("voice")
    hf.command_until, hf.cmd_held = nil, false
    player.run = nil
    vim.wait(1600)   -- past the same-keyword window
end
-- nothing starts while command mode listens (a reload in command mode started a reading at 22:05:09)
hf.command_until = vim.uv.now() + 5000
reads = {}
conv.shown[conv.bufs[A.key]].unread = {}
served["1"] = msgs(3, true)
conv.current = A
conv.load(A) flush()
ck("no autoplay in command mode", reads, {})
hf.command_until = nil

-- (2) a reading of the conversation left, held by command mode, does not block the next one
conv.open(B) flush()
player.run = { buf = conv.bufs[A.key], key = A.key, state = "loading", held = true, holders = { voice = true }, auto = true, items = {}, i = 1, idx = 0, gen = 0 }
hf.cmd_held = false
sounds, said, reads = {}, {}, {}
served["2"] = msgs(3, true)
conv.shown[conv.bufs[B.key]].unread = { [2] = true }
player.run = nil
player.run = { buf = conv.bufs[A.key], key = A.key, state = "loading", held = true, holders = { voice = true }, auto = true, items = {}, i = 1, idx = 0, gen = 0 }
conv.open(B) flush()
ck("the held reading of the old conversation is gone", player.run == nil or player.run.buf == conv.bufs[B.key], true)
ck("the new conversation's unread play", reads, { B.key })
sounds, said, reads = {}, {}, {}
player.run = { buf = conv.bufs[B.key], key = B.key, state = "loading", held = true, auto = true, items = {}, i = 1, idx = 0, gen = 0 }
served["1"] = msgs(3, false)
conv.shown[conv.bufs[A.key]].unread = {}
conv.open(A) flush()
ck("switching on from a held reading: stale run dropped", player.run, nil)
ck("and the switch is announced", said, { "Now on terminal_viz" })
if fails > 0 then print(fails .. " failure(s)") vim.cmd("cquit 1") end
print("ok")
vim.cmd("qa!")

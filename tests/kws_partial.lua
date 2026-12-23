-- 🧑 2026-12-22 "the NeoVim plugin recognizes the command start word and doesn't enter the command mode for another second. Make it so that they feel instantaneous":
-- `nvim --headless -u NONE -l tests/kws_partial.lua`. When the on-device spotter misses the word, the first partial that is the command (or start) word alone enters the mode
-- at once (the core's `on_missed_word`), within LIMIT_MS of wall clock; before, the mode waited for the utterance's final (the stream's repeated partial, seconds later).
-- A spotter hit enters the mode within LIMIT_MS as well, and nothing said after the word is lost.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice = require("zulip.voice")
local hf = require("zulip.handsfree")
local LIMIT_MS = 50
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
config.voice.start_word, config.voice.end_word, config.voice.command_word, config.voice.cancel_word = "attention", "tomato", "tornado", "potato"
config.voice.autoplay = false
config.voice.local_stt = { vim.fn.getcwd() .. "/tests/fake/wstt" }
config.voice.play_cmd = { "sh", "-c", "cat > /dev/null; sleep 0.4" }
vim.env.WSTT_FAKE_SCRIPT, vim.env.WSTT_FAKE_ARGS, vim.env.WSTT_FAKE_FINAL = vim.fn.tempname(), vim.fn.tempname(), ""
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
vim.notify = function() end
local clock = 1000000   -- the stream ends an utterance by time: a fake clock moves it (the latency is measured on the real one, vim.uv.hrtime)
vim.uv.now = function() return clock end
voice.STREAM_DEAD_MS, voice.KWS_DEAF_MS = math.huge, math.huge
local buf = vim.api.nvim_create_buf(false, true)
hf.ctx = { compose = function() return buf end, step = function() end }
hf.toggle(hf.ctx)
check("listening", vim.wait(8000, function() return hf.on and voice.listener ~= nil and voice.listener.partial ~= nil end, 20), true)
vim.wait(800, function() return false end)
local L = voice.listener
local take = ""
local function say(text) L.partial(take .. text) end
local function said(text) take = take .. text .. " " end
local STANDBY = "voice control: standby (say attention or tornado)"
local function ms_since(t0) return (vim.uv.hrtime() - t0) / 1e6 end
local function settle(ms) vim.wait(ms, function() return false end) end
local function back_to_standby() clock = clock + 2000; hf.kws("POTATO", L.tracker, 0); settle(600); check("back in standby", hf.label(), STANDBY) end

-- the spotter missed "Potato": its first partial enters command mode at once (the label the winbar shows, synchronously)
local t0 = vim.uv.hrtime()
say("Tornado.")
check("spotter missed the command word: COMMAND mode at the partial", hf.label(), "voice control: COMMAND mode")
check("within " .. LIMIT_MS .. " ms", ms_since(t0) < LIMIT_MS, true)
-- what follows the word in the same utterance is the command, not lost
local navs = {}
hf.ctx.step = function(unit, delta) navs[#navs + 1] = unit .. delta end
say("Tornado. Switch back.")
settle(100)
say("Tornado. Switch back. Next message.")
L.tick(); clock = clock + 6000; L.tick(); settle(300)
said("Tornado. Switch back. Next message.")
back_to_standby()

-- the spotter missed "Attention": input mode opens at the partial, and the words after it are the reply
t0 = vim.uv.hrtime()
say("Attention.")
check("spotter missed the start word: INPUT mode at the partial", hf.label(), "voice control: INPUT mode")
check("within " .. LIMIT_MS .. " ms (start word)", ms_since(t0) < LIMIT_MS, true)
say("Attention. Fix the build now.")
settle(200)
check("the words right after the start word are in the reply", vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), " ")), "Fix the build now.")
L.tick(); clock = clock + 6000; L.tick(); settle(300)
said("Attention. Fix the build now.")
back_to_standby()

-- the first partial already holds the word twice, or the word and its command: the mode at once, and the command runs
for _, first in ipairs({ "Tornado. Tornado.", "Tornado. Next message." }) do
    navs = {}
    t0 = vim.uv.hrtime()
    say(first)
    check("mode at the first partial: " .. first, hf.label(), "voice control: COMMAND mode")
    check("within " .. LIMIT_MS .. " ms: " .. first, ms_since(t0) < LIMIT_MS, true)
    L.tick(); clock = clock + 6000; L.tick(); settle(300)
    said(first)
    if first:find("Next") then vim.wait(6000, function() clock = clock + 20; L.tick(); return #navs > 0 end, 20) end   -- the core says "next message" first
    check("the command after the word runs: " .. first, #navs, first:find("Next") and 1 or 0)
    if hf.label() ~= STANDBY then back_to_standby() end
end

-- a spotter hit: the mode at once
t0 = vim.uv.hrtime()
clock = clock + 2000
hf.kws("TORNADO", L.tracker, 30)
check("spotter hit: COMMAND mode at once", hf.label(), "voice control: COMMAND mode")
check("within " .. LIMIT_MS .. " ms (spotter)", ms_since(t0) < LIMIT_MS, true)
back_to_standby()

-- the spotter caught the word and the session was cancelled before the transcript came: that transcript does not open it again
L.tick(); clock = clock + 6000; L.tick(); settle(300)
hf.kws("TORNADO", L.tracker, 60)
back_to_standby()
say("Tornado. Potato.")
settle(100)
check("a word already acted on does not act again", hf.label(), STANDBY)
said("Tornado. Potato.")

-- a partial that only contains the word among others is not acted on early (the final decides, as before)
L.tick(); clock = clock + 6000; L.tick(); settle(300)
say("I said tornado salad.")
check("the word inside a sentence is not a keyword", hf.label(), STANDBY)

hf.toggle(hf.ctx)
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("kws_partial ok")
os.exit(0)

-- Offline test of the loading sound (2026-12-01): `nvim --headless -u NONE -l tests/loading_sound.lua`.
-- Playback requested while the audio is loading: the sound starts after 150 ms (not seconds), goes through the audio actor, and stops the moment the audio is ready;
-- a load that ends sooner stays silent.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, player = require("zulip.voice"), require("zulip.player")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
if not require("zulip.audio").available() then
    print("SKIP loading sound: the voice core library loaded has no au_* functions")
    os.exit(0)
end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
config.voice.play_cmd = { "sleep", "30" }
local events = {}   -- { "start" | "stop", ms since the request }
local t0
local real_sound = voice.loading_sound
voice.loading_sound = function()
    events[#events + 1] = { "start", vim.uv.now() - t0 }
    local stop = real_sound()
    return function() events[#events + 1] = { "stop", vim.uv.now() - t0 }; stop() end
end
local real_tts, delay_ms = voice.tts, 0
voice.tts = function(texts, idx, cb)
    vim.defer_fn(function() real_tts(texts, idx, cb) end, delay_ms)
end
local function message(id) return { id = id, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = "Hello there.", flags = { "read" } } end
local function read()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Hello there." })
    events, t0 = {}, vim.uv.now()
    player.read(buf, "k" .. t0, { message(1) }, 0, function() end)
end

do -- slow load: the sound starts about 150 ms in, and stops once the audio plays
    delay_ms = 1200
    read()
    vim.wait(600, function() return #events > 0 end, 10)
    check("slow load: sound started", events[1] and events[1][1], "start")
    check("slow load: started at about 150 ms, not seconds", events[1] ~= nil and events[1][2] >= 140 and events[1][2] < 500, true)
    check("slow load: still playing while loading", #events, 1)
    check("slow load: audio plays after the delay", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    check("slow load: the sound stopped, once", vim.tbl_map(function(e) return e[1] end, events), { "start", "stop" })
    player.stop()
end

do -- quick load: no sound at all
    delay_ms = 0
    player.LOADING_SOUND_AFTER_MS = 5000   -- a load of any speed in this test is "quick"
    read()
    check("quick load: audio plays", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    vim.wait(300)
    check("quick load: no sound", events, {})
    player.stop()
end

os.exit(failures == 0 and 0 or 1)

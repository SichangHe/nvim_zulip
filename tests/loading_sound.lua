-- The loading sound (2026-12-01; the voice core's since ABI 3, 2026-12-12): `nvim --headless -u NONE -l tests/loading_sound.lua`.
-- The player reports its audio loading to the core (tag 27 on when a load starts, off when it ends or the reading stops); the waiting sound plays only by the core's
-- `sound <id> waiting` action, about 150 ms after the report (the core's timer 8), and stops the moment the audio is ready. The player has no timer of its own.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local voice, player, hf = require("zulip.voice"), require("zulip.player"), require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
config.voice.play_cmd = { "sleep", "30" }
check("the player keeps no loading-sound timer", player.LOADING_SOUND_AFTER_MS, nil)
check("voice has no loading sound of its own", voice.loading_sound, nil)
local events = {}   -- { kind, ms since the request }: "on"/"off" (tag 27 sent), "start"/"stop" (the waiting sound)
local t0, in_core_action = vim.uv.now(), false
local real_step = hf.step
hf.step = function(tag, text, a, ...)
    if tag == 27 then events[#events + 1] = { a == 1 and "on" or "off", vim.uv.now() - t0 } end
    in_core_action = true
    local r = { pcall(real_step, tag, text, a, ...) }
    in_core_action = false
    if not r[1] then error(r[2]) end
end
voice.play_loading = function(done)
    check("the waiting sound starts only by the core's action", in_core_action, true)
    events[#events + 1] = { "start", vim.uv.now() - t0 }
    require("zulip.audio").play({ max_ms = 100000 }, function(fin) return function() events[#events + 1] = { "stop", vim.uv.now() - t0 }; fin(); done() end end)
end
local real_tts, delay_ms = voice.tts, 0
voice.tts = function(texts, idx, cb)
    vim.defer_fn(function() real_tts(texts, idx, cb) end, delay_ms)
end
local function kinds() return vim.tbl_map(function(e) return e[1] end, events) end
local function message(id) return { id = id, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = "Hello there.", flags = { "read" } } end
local function read()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Hello there." })
    events, t0 = {}, vim.uv.now()
    player.read(buf, "k" .. t0, { message(1) }, 0, function() end)
end

do -- slow load: tag 27 on at once, the core's waiting sound about 150 ms in, both off once the audio plays
    delay_ms = 1200
    read()
    check("slow load: loading reported at once", events[1] and events[1][1], "on")
    vim.wait(600, function() return #events > 1 end, 10)
    check("slow load: the core started the waiting sound", events[2] and events[2][1], "start")
    check("slow load: started at about 150 ms, not seconds", events[2] ~= nil and events[2][2] >= 140 and events[2][2] < 500, true)
    check("slow load: audio plays after the delay", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    vim.wait(100, function() return false end, 10)
    local k = kinds()
    check("slow load: reported off and the sound stopped, once", { vim.tbl_contains(k, "off"), #vim.tbl_filter(function(x) return x == "stop" end, k), #vim.tbl_filter(function(x) return x == "start" end, k) }, { true, 1, 1 })
    player.stop()
end

do -- stopped while loading: reported off, the sound stops (it never stays on)
    delay_ms = 3000
    read()
    vim.wait(600, function() return vim.tbl_contains(kinds(), "start") end, 10)
    player.stop()
    vim.wait(200, function() return false end, 10)
    check("stop while loading: off reported, sound stopped", kinds(), { "on", "start", "off", "stop" })
    vim.wait(3200, function() return false end, 50)
    check("stop while loading: nothing after the late audio", kinds(), { "on", "start", "off", "stop" })
end

do -- quick load: no sound
    delay_ms = 0
    read()
    check("quick load: audio plays", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    local off = vim.iter(events):find(function(e) return e[1] == "off" end)
    vim.wait(300)
    if off and off[2] < 120 then check("quick load: no sound", vim.tbl_contains(kinds(), "start"), false)
    else print(("note: the quick load took %s ms here: its silence is not checked"):format(off and off[2] or "?")) end
    player.stop()
end

-- every child (the killed players) ends before Neovim does: a write still pending to a player's stdin is flushed during the exit, after Neovim gave SIGPIPE back
-- its default action, and the run died of it (exit 141, all checks passed; tests/all.sh under load, 2026-12-17)
local me = vim.fn.getpid()
vim.wait(5000, function()
    local left = vim.api.nvim_get_proc_children(me)
    for _, pid in ipairs(left) do pcall(vim.uv.kill, pid, 15) end
    return #left == 0
end, 20)
os.exit(failures == 0 and 0 or 1)

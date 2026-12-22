-- The connection coming back (DESIGN "Behavior still in the shells" item 16; migration step 4 left nvim on its own backoff): the voice core's tap machine
-- (`tap_step` Reconnected) decides, as on the web: a reading that failed to load is retried at once, a reading the human paused stays paused.
-- `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/reconnect_resume.lua`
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
voice.play_loading = function() end
config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
config.voice.play_cmd = { "sleep", "30" }
check("the player carries out the core's answer to a reconnect", type(player.reconnected), "function")
local function message(id) return { id = id, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = "Hello there. This is a reading.", flags = { "read" } } end
local function read(key)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Hello there. This is a reading." })
    player.read(buf, key, { message(1) }, 0, function() end)
end

do -- the audio failed to load while offline: the reconnect retries it now, not after the backoff
    local real_tts, calls, offline = voice.tts, 0, true
    voice.tts = function(texts, idx, cb, o)
        calls = calls + 1
        if offline then return vim.schedule(function() cb("offline") end) end
        return real_tts(texts, idx, cb, o)
    end
    read("a")
    check("offline: the load fails", vim.wait(3000, function() return player.run and player.run.state == "error" end, 10), true)
    vim.wait(2500, function() return false end, 50)   -- a few failures: the core's backoff is now seconds long
    offline = false
    local before = calls
    if player.reconnected then player.reconnected() end
    check("reconnected: the load is asked again at once", vim.wait(300, function() return calls > before end, 10), true)
    check("reconnected: it plays", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    voice.tts = real_tts
    player.stop()
end

do -- the human paused: the reconnect does not resume it
    read("b")
    check("paused case: plays", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    player.toggle_pause()
    check("paused by the human", player.paused(), true)
    if player.reconnected then player.reconnected() end
    vim.wait(300, function() return false end, 10)
    check("reconnected: still paused", player.paused(), true)
    player.stop()
end

do -- nothing was reading when the connection went (the laptop slept): the reconnect starts nothing, whatever reading was cut off earlier
    local conv = require("zulip.conversation")
    local real, asked = conv.resume_reading, false
    conv.resume_reading = function() asked = true return true end
    conv.current = { key = "c" }; conv.bufs = conv.bufs or {}; conv.bufs.c = vim.api.nvim_create_buf(false, true)
    player.stop()
    player.connection_lost()
    player.reconnected()
    check("asleep with nothing reading: nothing starts", asked, false)
    conv.resume_reading = real
end

if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("reconnect resume ok")
os.exit(0)

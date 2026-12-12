-- 🧑 "Indicator sounds sometimes disappear": since the core says problems as sentences, a sentence that cannot be spoken (speech fails, e.g. "Connection lost." with the
-- voice service unreachable, or takes over 4 s) plays the notice tone instead, and the core hears its end; spoken speech plays no tone.
-- `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/say_fallback.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local voice, hf, audio = require("zulip.voice"), require("zulip.handsfree"), require("zulip.audio")
vim.notify = function() end
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local tones = {}
voice.play_earcon = function(kind, then_do) tones[#tones + 1] = kind; if then_do then vim.schedule(then_do) end end
local function settle(ms) vim.wait(ms or 100, function() return false end, 10) end

-- voice.say itself reports whether it spoke: a failing service answers false at once
local real_tts = voice.tts
voice.tts = function(_, _, cb) vim.schedule(function() cb("offline") end) end
local got
voice.say("Connection lost.", function(ok) got = ok end)
check("say reports a failure", vim.wait(1000, function() return got ~= nil end, 10) and got, false)
-- speech that never comes: false after 4 s
voice.tts = function() end
got = nil
voice.say("The upload failed.", function(ok) got = ok end)
check("say gives up after 4 s with false", vim.wait(5000, function() return got ~= nil end, 20) and got, false)

-- the core's `say` action falls back to the notice tone, then reports the sound done (the core's line moves on)
voice.tts = function(_, _, cb) vim.schedule(function() cb("offline") end) end
hf.conn(2)
check("the unspoken sentence became the notice tone", vim.wait(1000, function() return #tones > 0 end, 10) and tones, { "notice" })
settle(200)
check("its end reached the core (nothing playing or queued)", { hf.sound_busy(), audio.current() }, { false, nil })
hf.conn(0); settle(300)
check("the next sentence plays too (a tone again)", tones, { "notice", "notice" })

-- spoken speech: no tone
tones = {}
voice.say = function(_, then_do) vim.schedule(function() then_do(true) end) end
hf.conn(2); settle(300)
check("spoken: no tone", tones, {})
voice.tts = real_tts
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("say fallback ok")
os.exit(0)

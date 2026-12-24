--- The silence around a tone, headless: `nvim --headless -u NONE -l tests/tone_silence.lua`.
--- 🧑 2026-12-23 "sometimes. You don't play the notification sounds when things start or end": ffplay on macOS drops the end of a sound, and a speaker that slept swallows its start.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
vim.fn.writefile({ "#!/bin/sh", "cat > " .. dir .. "/sound.wav" }, dir .. "/play")
vim.fn.system({ "chmod", "+x", dir .. "/play" })
require("zulip.config").voice.play_cmd = { dir .. "/play" }
local voice, player = require("zulip.voice"), require("zulip.player")
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
--- Plays `kind`; the ms of silence before it, of sound, and of silence after it.
local function play(kind)
    local done = false
    voice.play_earcon(kind, function() done = true end)
    ck(kind .. " ends", vim.wait(3000, function() return done end, 5))
    local f = assert(io.open(dir .. "/sound.wav", "rb")); local pcm = f:read("*a"):sub(45); f:close()
    local first, last
    for i = 1, #pcm, 2 do if pcm:byte(i) ~= 0 or pcm:byte(i + 1) ~= 0 then first = first or i; last = i end end
    return (first - 1) / 32, (last - first) / 32, (#pcm - last) / 32
end
for _, kind in ipairs({ "tick", "ready", "done" }) do
    player.audio_end_ms = nil   -- nothing played yet: the speaker may sleep
    local before, sound, after = play(kind)
    local want = #voice.EARCON_NOTES[kind] * 100
    ck(kind .. " after a quiet time: silence first", before >= 100 and before < 110, before)
    ck(kind .. " is whole", math.abs(sound - want) < 5, sound)
    ck(kind .. " has silence behind it", after >= 100, after)
    before, _, after = play(kind)   -- right after another sound: at once
    ck(kind .. " right after a sound: at once", before < 5, before)
    ck(kind .. " again has silence behind it", after >= 100, after)
end
print(fails == 0 and "ok tone_silence" or ("FAILED " .. fails))
os.exit(fails == 0 and 0 or 1)
